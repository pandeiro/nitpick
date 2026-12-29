# SPDX-License-Identifier: AGPL-3.0-only
import asyncdispatch, json, times, options
import jester
import router_utils
import ".."/[types, redis_cache, auth, editions]
import ../views/[general, stats]

proc collectFeedStats(): Future[JsonNode] {.async.} =
  let
    listNames = await getListNames()
    edition = await latestEdition()
    lastEdition = if edition.isSome: $fromUnix(edition.get.publishedAt).local
                  else: "never"
  var
    listsJson = newJArray()
    counted: seq[string]
    totalTweets = 0
    followingCount = 0

  for name in listNames:
    let members = await getListMembers(name)
    var tweets = 0
    for m in members:
      let n = await countUserTimeline(m)
      tweets += n
      if m notin counted:
        counted.add m
        totalTweets += n
    listsJson.add(%*{
      "name": name,
      "members": members.len,
      "tweets": tweets
    })
  followingCount = counted.len

  result = %*{
    "tweetCount": totalTweets,
    "followingCount": followingCount,
    "lastEdition": lastEdition,
    "lists": listsJson
  }

template respStats*(cfg: Config) =
  let
    prefs = requestPrefs()
    feedStats = await collectFeedStats()
    poolHealth = getSessionPoolHealth()
  let statsJson = %*{
    "feed": feedStats,
    "sessions": poolHealth{"sessions"},
    "requests": poolHealth{"requests"},
    "editions": editionsHealthJson()
  }
  let html = renderStats(statsJson)
  resp renderMain(html, request, cfg, prefs, "Stats")

proc createStatsRouter*(cfg: Config) =
  router stats:
    get "/stats":
      respStats(cfg)
