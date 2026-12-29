# SPDX-License-Identifier: AGPL-3.0-only
import std/[asyncdispatch, httpclient, json, strutils, tables, sets, options, times, algorithm, logging]
import types, editions_core

type
  LlmItem* = object
    tweet*: Tweet
    lists*: seq[string]
    score*: float

  Group = object
    tweet: Tweet
    retweeters: seq[string]
    lists: seq[string]
    score: float

  LlmInput* = object
    text*: string
    authors*: Table[string, string]
    dropped*: int

const systemPrompt = """You summarize what a group of followed Twitter accounts talked about since the last edition.
Each input line is: id | @author | lists | time | likes/retweets/views | text | optional quoted text.
Group tweets into at most 8 topics that several different accounts discussed. Skip one-off posts.
Answer with JSON only, no prose, in this shape:
{"topics":[{"title":"short title","summary":"at most two sentences","tweet_ids":["id", "..."],"continuing":false}]}
Use only ids from the input. Set "continuing" to true when a topic continues one from the previous edition summary; include such topics only if there is something new."""

proc clip(s: string; n: int): string =
  s.replace('\n', ' ').replace('|', '/').clipRunes(n)

proc chatContent*(body: string): string =
  let choices = parseJson(body){"choices"}.getElems
  if choices.len == 0:
    raise newException(ValueError, "no choices in LLM response: " & body.clip(300))
  result = choices[0]{"message", "content"}.getStr
  if result.len == 0:
    raise newException(ValueError, "empty LLM message")

proc buildLlmInput*(items: seq[LlmItem]; maxTokens: int): LlmInput =
  var groups: seq[Group]
  var index = initTable[int64, int]()
  for item in items:
    let t = item.tweet
    if t.isNil: continue
    let
      orig = if t.retweet.isSome: t.retweet.get else: t
      rter = if t.retweet.isSome: t.user.username else: ""
    if orig.isNil or orig.id == 0: continue
    if orig.id notin index:
      index[orig.id] = groups.len
      groups.add Group(tweet: orig, score: item.score)
    let g = addr groups[index[orig.id]]
    if rter.len > 0 and rter notin g.retweeters: g.retweeters.add rter
    for l in item.lists:
      if l notin g.lists: g.lists.add l
    g.score = max(g.score, item.score)

  groups.sort(proc (a, b: Group): int = cmp(b.score, a.score))

  let budget = maxTokens * 4
  var lines: seq[string]
  var used = 0
  for g in groups:
    let (t, rters, lists) = (g.tweet, g.retweeters, g.lists)
    var line = $t.id & " | @" & t.user.username & " | " & lists.join(",") & " | " &
      t.time.format("HH:mm") & " | " & $t.stats.likes & "/" & $t.stats.retweets & "/" &
      $t.stats.views & " | " & clip(t.text, 400)
    if t.quote.isSome and not t.quote.get.isNil:
      line &= " | quoted @" & t.quote.get.user.username & ": " & clip(t.quote.get.text, 200)
    if rters.len > 0:
      line &= " | retweeted by @" & rters.join(", @")
    if used + line.len > budget:
      inc result.dropped
      continue
    used += line.len + 1
    lines.add line
    result.authors[$t.id] = t.user.username.toLowerAscii
  result.text = lines.join("\n")

proc previousSummary*(prev: Edition): string =
  for t in prev.topics:
    result.add "- " & t.title & ": " & t.summary & "\n"

proc extractJson(content: string): JsonNode =
  let
    a = content.find('{')
    b = content.rfind('}')
  if a < 0 or b <= a:
    raise newException(ValueError, "no JSON object in response")
  parseJson(content[a .. b])

proc validateTopics*(content: string; authors: Table[string, string];
                     minAuthors = 2): seq[Topic] =
  let js = extractJson(content)
  let topics = js{"topics"}
  if topics.isNil or topics.kind != JArray:
    raise newException(ValueError, "missing topics array")
  for t in topics:
    var
      topic = Topic(title: t{"title"}.getStr.strip, summary: t{"summary"}.getStr.strip,
                    continuing: t{"continuing"}.getBool)
      seenAuthors = initHashSet[string]()
    for idNode in t{"tweet_ids"}.getElems:
      let id = if idNode.kind == JString: idNode.getStr else: $idNode
      if id in authors and id notin topic.tweetIds:
        topic.tweetIds.add id
        seenAuthors.incl authors[id]
    if topic.title.len == 0 or seenAuthors.len < minAuthors: continue
    result.add topic
    if result.len == 8: break

proc requestTopics*(cfg: Config; input: LlmInput; previous, sessionId: string): Future[seq[Topic]] {.async.} =
  if cfg.llmApiKey.len == 0:
    raise newException(ValueError, "NITPICK_LLM_API_KEY is not set")
  var user = ""
  if previous.len > 0:
    user &= "Previous edition summary:\n" & previous & "\n"
  if input.dropped > 0:
    user &= "(" & $input.dropped & " lower-engagement tweets omitted)\n"
  user &= "Tweets:\n" & input.text
  let body = %*{
    "model": cfg.llmModel,
    "temperature": 0.3,
    "messages": [
      {"role": "system", "content": systemPrompt},
      {"role": "user", "content": user}
    ]
  }
  let client = newAsyncHttpClient(userAgent = "nitpick-editions/1.0", headers = newHttpHeaders({
    "Authorization": "Bearer " & cfg.llmApiKey,
    "Content-Type": "application/json",
    "x-opencode-session": sessionId
  }))
  try:
    let fut = client.post(cfg.llmBaseUrl.strip(chars = {'/'}, leading = false) & "/chat/completions", $body)
    if not await fut.withTimeout(cfg.llmTimeoutSeconds * 1000):
      raise newException(IOError, "LLM request timed out")
    let resp = fut.read
    let text = await resp.body
    if not resp.code.is2xx:
      raise newException(IOError, "LLM request failed: " & resp.status & " " & text.clip(300))
    result = validateTopics(chatContent(text), input.authors)
  finally:
    client.close()

proc generateTopics*(cfg: Config; input: LlmInput; previous, sessionId: string): Future[(seq[Topic], string)] {.async.} =
  var lastError = ""
  for attempt in 1 .. 2:
    try:
      return (await requestTopics(cfg, input, previous, sessionId), "")
    except CatchableError as e:
      lastError = e.msg
      warn "[editions] Talked-about attempt ", attempt, " failed: ", e.msg
  return (@[], lastError)
