# SPDX-License-Identifier: AGPL-3.0-only
import std/[times, strutils, algorithm, hashes, tables, sets, json, math]
import types

type
  ProbeMode* = enum
    probeOff = "off"
    probeShadow = "shadow"
    probeFilter = "filter"

  CappedUser* = object
    username*: string
    estMissed*: int

  ListSummary* = object
    name*: string
    newCount*: int
    activeAccounts*: int
    topTweetIds*: seq[string]

  AccountCount* = object
    username*: string
    count*: int

  Topic* = object
    title*: string
    summary*: string
    tweetIds*: seq[string]
    continuing*: bool

  ProbeSummary* = object
    mode*: string
    predictedChanged*: int
    falseNegatives*: seq[string]

  SessionSummary* = object
    id*: string
    users*: int
    requests*: int
    benched*: bool

  Edition* = object
    id*: string
    slot*: string
    status*: string
    target*: int64
    startedAt*: int64
    publishedAt*: int64
    windowStart*: int64
    tweets*: int
    accounts*: int
    totalAccounts*: int
    fetched*: int
    requests*: int
    sessions*: seq[SessionSummary]
    missing*: seq[string]
    capped*: seq[CappedUser]
    probe*: ProbeSummary
    lists*: seq[ListSummary]
    busiest*: seq[AccountCount]
    topics*: seq[Topic]
    topicsError*: string

  FeedEntry* = tuple[time: int64, id: int64]

proc parseProbeMode*(s: string): ProbeMode =
  case s.toLowerAscii
  of "shadow": probeShadow
  of "filter": probeFilter
  else: probeOff

proc parseEditionTimes*(s: string): seq[(int, int)] =
  for part in s.split(','):
    let p = part.strip
    if p.len == 0: continue
    let hm = p.split(':')
    if hm.len != 2:
      raise newException(ValueError, "invalid edition time: " & p)
    let (h, m) = (parseInt(hm[0]), parseInt(hm[1]))
    if h notin 0..23 or m notin 0..59:
      raise newException(ValueError, "invalid edition time: " & p)
    result.add (h, m)
  result.sort()

proc slotName*(hour: int): string =
  if hour < 11: "morning"
  elif hour < 15: "midday"
  else: "evening"

proc editionTitle*(slot: string): string =
  case slot
  of "morning": "Morning Edition"
  of "midday": "Midday Edition"
  of "evening": "Evening Edition"
  else: "Special Edition"

proc localTarget(day: DateTime; h, m: int): Time =
  dateTime(day.year, day.month, day.monthday, h, m, 0, zone = local()).toTime

proc nextTarget*(now: Time; times: seq[(int, int)]): Time =
  let today = now.local
  for offset in 0 .. 2:
    let day = today + offset.days
    for (h, m) in times:
      let t = localTarget(day, h, m)
      if t > now:
        return t
  raise newException(ValueError, "no edition times configured")

proc editionId*(target: Time): string =
  target.local.format("yyyy-MM-dd'-'HHmm")

proc estimatedDuration*(requestsPerSession, minGap, maxGap: int; pace: float): int =
  int(ceil(float(requestsPerSession) * (minGap + maxGap).float / 2.0 * pace))

proc startTime*(target: Time; estSeconds, bufferSeconds, jitterSeconds: int): Time =
  target - initDuration(seconds = estSeconds + bufferSeconds + jitterSeconds)

proc assignSession*(username: string; ring: seq[int64]; benched: HashSet[int64]): int64 =
  if ring.len == 0: return 0
  let start = abs(hash(username.toLowerAscii)) mod ring.len
  for i in 0 ..< ring.len:
    let id = ring[(start + i) mod ring.len]
    if id notin benched:
      return id
  0

proc pagesFromDelta*(delta, maxPages: int): int =
  if delta == 0: 0
  elif delta < 0: 1
  else: min(maxPages, (delta + 19) div 20)

proc isCaughtUp*(lastThreadMaxId, highWater: int64; hasCursor: bool): bool =
  highWater == 0 or not hasCursor or lastThreadMaxId <= highWater

proc engagement*(tweet: Tweet): int =
  tweet.stats.likes + 2 * tweet.stats.retweets + tweet.stats.replies

proc median*(values: seq[int]): float =
  if values.len == 0: return 0
  let s = values.sorted
  if s.len mod 2 == 1: s[s.len div 2].float
  else: (s[s.len div 2 - 1] + s[s.len div 2]).float / 2.0

proc relativeEngagement*(tweet: Tweet; history: seq[int]): float =
  let e = tweet.engagement.float
  if history.len < 5: e
  else: e / max(1.0, median(history))

proc mergeFeedEntries*(perUser: seq[seq[FeedEntry]]; before: FeedEntry;
                       limit: int): tuple[entries: seq[FeedEntry], more: bool] =
  var
    seen = initHashSet[int64]()
    all: seq[FeedEntry]
  for entries in perUser:
    for e in entries:
      if before.time > 0 and (e.time > before.time or
                              (e.time == before.time and e.id >= before.id)):
        continue
      if seen.containsOrIncl(e.id): continue
      all.add e
  all.sort(proc (a, b: FeedEntry): int =
    result = cmp(b.time, a.time)
    if result == 0: result = cmp(b.id, a.id))
  result.more = all.len > limit
  result.entries = if all.len > limit: all[0 ..< limit] else: all

proc encodeCursor*(e: FeedEntry): string =
  $e.time & ":" & $e.id

proc decodeCursor*(s: string): FeedEntry =
  let parts = s.split(':')
  if parts.len != 2: return (0'i64, 0'i64)
  try: (parseBiggestInt(parts[0]).int64, parseBiggestInt(parts[1]).int64)
  except ValueError: (0'i64, 0'i64)

proc topByCount*(counts: Table[string, int]; n: int): seq[AccountCount] =
  for name, count in counts:
    if count > 0:
      result.add AccountCount(username: name, count: count)
  result.sort(proc (a, b: AccountCount): int =
    result = cmp(b.count, a.count)
    if result == 0: result = cmp(a.username, b.username))
  if result.len > n: result.setLen n

proc toJsonString*(e: Edition): string = $(%e)

proc parseEdition*(s: string): Edition =
  if s.len == 0: return
  try: result = to(parseJson(s), Edition)
  except CatchableError: discard
