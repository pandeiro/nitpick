import std/[unittest, times, sets, tables, options, os, strutils]
import ../src/[types, editions_core, llm]

proc utcTime(y, mo, d, h, mi: int): Time =
  dateTime(y, Month(mo), d, h, mi, 0, zone = utc()).toTime

proc tweet(id: int64; user: string; likes = 0; rt: Tweet = nil): Tweet =
  result = Tweet(id: id, user: User(username: user), text: "text " & $id,
                 stats: TweetStats(likes: likes),
                 time: fromUnix(1_800_000_000 + id).utc)
  if not rt.isNil:
    result.retweet = some(rt)

suite "schedule":
  let times = parseEditionTimes("18:00, 08:30,12:00")

  test "times are parsed and sorted":
    check times == @[(8, 30), (12, 0), (18, 0)]
    expect ValueError: discard parseEditionTimes("25:00")

  test "next target crosses into the next day":
    check getEnv("TZ") == "America/New_York"
    check nextTarget(utcTime(2026, 6, 10, 23, 0), times) == utcTime(2026, 6, 11, 12, 30)

  test "spring forward day uses EDT":
    check nextTarget(utcTime(2026, 3, 8, 5, 0), times) == utcTime(2026, 3, 8, 12, 30)
    check nextTarget(utcTime(2026, 3, 7, 23, 30), times) == utcTime(2026, 3, 8, 12, 30)

  test "fall back day uses EST":
    check nextTarget(utcTime(2026, 11, 1, 4, 0), times) == utcTime(2026, 11, 1, 13, 30)
    check nextTarget(utcTime(2026, 11, 1, 13, 31), times) == utcTime(2026, 11, 1, 17, 0)

  test "slot names and ids":
    check slotName(8) == "morning"
    check slotName(12) == "midday"
    check slotName(18) == "evening"
    check editionId(utcTime(2026, 11, 1, 13, 30)) == "2026-11-01-0830"

  test "start time subtracts duration, buffer and jitter":
    let est = estimatedDuration(10, 15, 40, 1.0)
    check est == 275
    let target = utcTime(2026, 6, 10, 12, 30)
    check startTime(target, est, 300, 60) == target - initDuration(seconds = 635)

suite "sessions":
  let ring = @[11'i64, 22, 33]

  test "assignment is stable and falls back to the next healthy session":
    let primary = assignSession("someuser", ring, initHashSet[int64]())
    check primary == assignSession("SomeUser", ring, initHashSet[int64]())
    let idx = ring.find(primary)
    let fallback = assignSession("someuser", ring, [primary].toHashSet)
    check fallback == ring[(idx + 1) mod ring.len]
    check assignSession("someuser", ring, ring.toHashSet) == 0

suite "fetching":
  test "probe delta to pages":
    check pagesFromDelta(0, 3) == 0
    check pagesFromDelta(-2, 3) == 1
    check pagesFromDelta(1, 3) == 1
    check pagesFromDelta(20, 3) == 1
    check pagesFromDelta(21, 3) == 2
    check pagesFromDelta(500, 3) == 3

  test "caught up when the page bottom reaches the high-water mark":
    check isCaughtUp(100, 0, true)
    check isCaughtUp(500, 900, true)
    check isCaughtUp(900, 900, true)
    check not isCaughtUp(901, 900, true)
    check isCaughtUp(901, 900, false)

suite "feed merge":
  test "merges, dedupes, orders ties by id and pages with a cursor":
    let a = @[(300'i64, 30'i64), (200'i64, 21'i64), (100'i64, 10'i64)]
    let b = @[(200'i64, 22'i64), (200'i64, 21'i64), (50'i64, 5'i64)]
    let page1 = mergeFeedEntries(@[a, b], (0'i64, 0'i64), 3)
    check page1.entries == @[(300'i64, 30'i64), (200'i64, 22'i64), (200'i64, 21'i64)]
    check page1.more
    let cursor = decodeCursor(encodeCursor(page1.entries[^1]))
    let page2 = mergeFeedEntries(@[a, b], cursor, 3)
    check page2.entries == @[(100'i64, 10'i64), (50'i64, 5'i64)]
    check not page2.more
    check decodeCursor("garbage") == (0'i64, 0'i64)

suite "stats":
  test "relative engagement uses the account median once there is history":
    let t = tweet(1, "a", likes = 100)
    check relativeEngagement(t, @[1, 2, 3]) == 100.0
    check relativeEngagement(t, @[10, 10, 50, 50, 50]) == 2.0
    check relativeEngagement(t, @[0, 0, 0, 0, 0]) == 100.0

  test "edition round-trips through JSON":
    let e = Edition(id: "2026-11-01-0830", slot: "morning", status: "partial",
                    missing: @["x"], topics: @[Topic(title: "t", tweetIds: @["1"])])
    let back = parseEdition(e.toJsonString)
    check back.id == e.id
    check back.missing == @["x"]
    check back.topics[0].tweetIds == @["1"]
    check parseEdition("not json").id == ""

suite "llm":
  test "retweets of the same tweet collapse into one line":
    let orig = tweet(10, "author", likes = 5)
    let items = @[
      LlmItem(tweet: tweet(11, "fan1", rt = orig), lists: @["LLM"], score: 1),
      LlmItem(tweet: tweet(12, "fan2", rt = orig), lists: @["Iran"], score: 2),
      LlmItem(tweet: tweet(13, "other"), lists: @["LLM"], score: 3)
    ]
    let input = buildLlmInput(items, 10_000)
    check input.authors.len == 2
    check input.authors["10"] == "author"
    check "retweeted by @fan1, @fan2" in input.text
    check "LLM,Iran" in input.text

  test "token budget drops the lowest-ranked tweets":
    var items: seq[LlmItem]
    for i in 1 .. 50:
      items.add LlmItem(tweet: tweet(i.int64, "u" & $i), score: i.float)
    let input = buildLlmInput(items, 50)
    check input.dropped > 0
    check "50" in input.authors
    check "1" notin input.authors

  test "topics drop unknown ids and single-author topics":
    let authors = {"1": "a", "2": "b", "3": "a"}.toTable
    let content = """Sure: {"topics":[
      {"title":"Real","summary":"s","tweet_ids":["1","2","999"],"continuing":true},
      {"title":"Solo","summary":"s","tweet_ids":["1","3"]},
      {"title":"Made up","summary":"s","tweet_ids":["998","999"]}]}"""
    let topics = validateTopics(content, authors)
    check topics.len == 1
    check topics[0].tweetIds == @["1", "2"]
    check topics[0].continuing
    expect ValueError: discard validateTopics("no json here", authors)
