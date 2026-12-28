# SPDX-License-Identifier: AGPL-3.0-only
import asyncdispatch, times, strformat, strutils, tables, hashes, algorithm, options, json
import redis, redpool, flatty, supersnappy

import types, api

const
  redisNil = "\0\0"
  baseCacheTime = 60 * 60
  feedCacheTime* = 24 * 60 * 60

var
  pool: RedisPool
  rssCacheTime: int
  listCacheTime*: int

template dawait(future) =
  discard await future

# flatty can't serialize DateTime, so we need to define this
proc toFlatty*(s: var string, x: DateTime) =
  s.toFlatty(x.toTime().toUnix())

proc fromFlatty*(s: string, i: var int, x: var DateTime) =
  var unix: int64
  s.fromFlatty(i, unix)
  x = fromUnix(unix).utc()

proc setCacheTimes*(cfg: Config) =
  rssCacheTime = cfg.rssCacheTime * 60
  listCacheTime = cfg.listCacheTime * 60

proc migrate*(key, match: string) {.async.} =
  pool.withAcquire(r):
    let hasKey = await r.get(key)
    if hasKey == redisNil:
      let list = await r.scan(newCursor(0), match, 100000)
      r.startPipelining()
      for item in list:
        dawait r.del(item)
      await r.setk(key, "true")
      dawait r.flushPipeline()

proc initRedisPool*(cfg: Config) {.async.} =
  try:
    pool = await newRedisPool(cfg.redisConns, cfg.redisMaxConns,
                              host=cfg.redisHost, port=cfg.redisPort,
                              password=cfg.redisPassword)

    await migrate("flatty", "*:*")
    await migrate("snappyRss", "rss:*")
    await migrate("userBuckets", "p:*")
    await migrate("profileDates", "p:*")
    await migrate("profileStats", "p:*")
    await migrate("userType", "p:*")
    await migrate("verifiedType", "p:*")
    await migrate("editionsFeedCleanup", "nitpick:feed:*")
    await migrate("editionsStatsCleanup", "nitpick:stats:*")

    pool.withAcquire(r):
      # optimize memory usage for user ID buckets
      await r.configSet("hash-max-ziplist-entries", "1000")

  except OSError:
    stdout.write "Failed to connect to Redis.\n"
    stdout.flushFile
    quit(1)

template uidKey(name: string): string = "pid:" & $(hash(name) div 1_000_000)
template userKey(name: string): string = "p:" & name
template listKey(l: List): string = "l:" & l.id
template tweetKey(id: int64): string = "t:" & $id
template timelineKey(name: string): string = "tl:" & toLower(name)
template userStateKey(name: string): string = "nitpick:user:" & toLower(name)
template editionKey(id: string): string = "nitpick:edition:" & id
template editionsKey(): string = "nitpick:editions"
template editionLockKey(): string = "nitpick:edition:lock"
template sessionHealthKey(id: int64): string = "nitpick:session:" & $id

const userStateTtl = 30 * 24 * 60 * 60

proc get(query: string): Future[string] {.async.} =
  pool.withAcquire(r):
    result = await r.get(query)

proc setEx(key: string; time: int; data: string) {.async.} =
  pool.withAcquire(r):
    dawait r.setEx(key, time, data)

proc cacheUserId*(username, id: string) {.async.} =
  if username.len == 0 or id.len == 0: return
  let name = toLower(username)
  pool.withAcquire(r):
    dawait r.hSet(name.uidKey, name, id)

proc cache*(data: List) {.async.} =
  await setEx(data.listKey, listCacheTime, compress(toFlatty(data)))

proc cache*(data: PhotoRail; name: string) {.async.} =
  await setEx("pr2:" & toLower(name), baseCacheTime * 2, compress(toFlatty(data)))

proc cache*(data: User; ttl = baseCacheTime) {.async.} =
  if data.username.len == 0: return
  let name = toLower(data.username)
  await cacheUserId(name, data.id)
  pool.withAcquire(r):
    if (await r.ttl(name.userKey)) <= ttl:
      dawait r.setEx(name.userKey, ttl, compress(toFlatty(data)))

proc cache*(data: Tweet; ttl = baseCacheTime) {.async.} =
  if data.isNil or data.id == 0: return
  let key = data.id.tweetKey
  pool.withAcquire(r):
    if (await r.ttl(key)) <= ttl:
      dawait r.setEx(key, ttl, compress(toFlatty(data)))

proc cache*(tweets: seq[Tweet]; ttl = baseCacheTime) {.async.} =
  for tweet in tweets:
    await cache(tweet, ttl)

proc cacheThreads*(threads: seq[seq[Tweet]]) {.async.} =
  for thread in threads:
    await cache(thread)

proc cacheRss*(query: string; rss: Rss) {.async.} =
  let key = "rss:" & query
  pool.withAcquire(r):
    dawait r.hSet(key, "min", rss.cursor)
    if rss.cursor != "suspended":
      dawait r.hSet(key, "rss", compress(rss.feed))
    dawait r.expire(key, rssCacheTime)

template deserialize(data, T) =
  try:
    result = fromFlatty(uncompress(data), T)
  except:
    echo "Decompression failed($#): '$#'" % [astToStr(T), data]

proc getUserId*(username: string; sessionId = 0'i64): Future[string] {.async.} =
  let name = toLower(username)
  pool.withAcquire(r):
    result = await r.hGet(name.uidKey, name)
    if result == redisNil:
      let user = await getGraphUser(username, sessionId)
      if user.suspended:
        return "suspended"
      else:
        await all(cacheUserId(name, user.id), cache(user))
        return user.id

proc getCachedUserId*(username: string): Future[string] {.async.} =
  let name = toLower(username)
  pool.withAcquire(r):
    result = await r.hGet(name.uidKey, name)
  if result == redisNil:
    result.setLen 0

proc getCachedUser*(username: string; fetch=true): Future[User] {.async.} =
  let prof = await get("p:" & toLower(username))
  if prof != redisNil:
    prof.deserialize(User)
  elif fetch:
    result = await getGraphUser(username)
    await cache(result)

proc getCachedUsername*(userId: string): Future[string] {.async.} =
  let
    key = "i:" & userId
    username = await get(key)

  if username != redisNil:
    result = username
  else:
    let user = await getGraphUserById(userId)
    result = user.username
    await setEx(key, baseCacheTime, result)
    if result.len > 0 and user.id.len > 0:
      await all(cacheUserId(result, user.id), cache(user))

proc getCachedTweet*(id: int64; fetch=true): Future[Tweet] {.async.} =
  if id == 0: return
  let tweet = await get(id.tweetKey)
  if tweet != redisNil:
    tweet.deserialize(Tweet)
  elif fetch:
    let conv = await getTweet($id)
    if not conv.isNil and not conv.tweet.isNil:
      result = conv.tweet
      await cache(result)

proc getCachedTweets*(ids: seq[int64]): Future[seq[Tweet]] {.async.} =
  result = @[]
  for id in ids:
    let tweet = await getCachedTweet(id, fetch=false)
    if not tweet.isNil:
      result.add tweet

proc getCachedPhotoRail*(id: string): Future[PhotoRail] {.async.} =
  if id.len == 0: return
  let rail = await get("pr2:" & toLower(id))
  if rail != redisNil:
    rail.deserialize(PhotoRail)
  else:
    result = await getPhotoRail(id)
    await cache(result, id)

proc getCachedList*(username=""; slug=""; id=""): Future[List] {.async.} =
  let list = if id.len == 0: redisNil
             else: await get("l:" & id)

  if list != redisNil:
    list.deserialize(List)
  else:
    if id.len > 0:
      result = await getGraphList(id)
    else:
      result = await getGraphListBySlug(username, slug)
    await cache(result)

proc getCachedRss*(key: string): Future[Rss] {.async.} =
  let k = "rss:" & key
  pool.withAcquire(r):
    result.cursor = await r.hGet(k, "min")
    if result.cursor.len > 2:
      if result.cursor != "suspended":
        let feed = await r.hGet(k, "rss")
        if feed.len > 0 and feed != redisNil:
          try: result.feed = uncompress feed
          except: echo "Decompressing RSS failed: ", feed
    else:
      result.cursor.setLen 0

template followingKey(): string = "following:global"
template listsKey(): string = "following:lists"
template listKey(name: string): string = 
  if name == "default": "following:global"
  else: "following:list:" & name
template pinnedIdsKey(): string = "pinned:ids"
template pinnedTweetKey(tweetId: int64): string = "pinned:" & $tweetId

proc isPinned*(tweetId: int64): Future[bool] {.async.} =
  pool.withAcquire(r):
    result = await r.sIsMember(pinnedIdsKey(), $tweetId)

proc addPinnedTweet*(tweet: Tweet): Future[bool] {.async.} =
  if tweet.isNil or tweet.id == 0: return false
  let tweetId = $tweet.id
  pool.withAcquire(r):
    # Add to pinned IDs set (idempotent)
    discard await r.sAdd(pinnedIdsKey(), tweetId)
    # Store serialized tweet data without expiry (persistent until unpinned)
    await r.setk(pinnedTweetKey(tweet.id), compress(toFlatty(tweet)))
    result = true

proc removePinnedTweet*(tweetId: int64): Future[bool] {.async.} =
  pool.withAcquire(r):
    # Remove from pinned IDs set
    discard await r.sRem(pinnedIdsKey(), $tweetId)
    # Delete tweet data key
    dawait r.del(pinnedTweetKey(tweetId))
    result = true

proc getPinnedTweets*(): Future[seq[Tweet]] {.async.} =
  pool.withAcquire(r):
    let ids = await r.sMembers(pinnedIdsKey())
    result = @[]
    for id in ids:
      if id.len == 0: continue
      let data = await r.get(pinnedTweetKey(parseBiggestInt(id)))
      if data != redisNil and data.len > 0:
        try:
          let tweet = fromFlatty(uncompress(data), Tweet)
          if not tweet.isNil:
            result.add(tweet)
        except:
          discard # Skip corrupted/missing data
    # Sort by time descending (newest first)
    result.sort(proc (a, b: Tweet): int = cmp(b.time, a.time))

proc setPinnedStatus*(tweets: seq[Tweet]) {.async.} =
  # Batch check pin status for multiple tweets
  for tweet in tweets:
    if tweet != nil and tweet.id != 0:
      tweet.pinned = await isPinned(tweet.id)

proc setPinnedStatus*(threads: seq[seq[Tweet]]) {.async.} =
  for thread in threads:
    await setPinnedStatus(thread)

proc isFollowing*(username: string): Future[bool] {.async.} =
  if username.len == 0: return false
  let name = toLower(username)
  pool.withAcquire(r):
    result = await r.sIsMember(followingKey(), name)

proc followUser*(username: string): Future[bool] {.async.} =
  if username.len == 0: return false
  let name = toLower(username)
  pool.withAcquire(r):
    result = (await r.sAdd(followingKey(), name)) == 1

proc unfollowUser*(username: string): Future[bool] {.async.} =
  if username.len == 0: return false
  let name = toLower(username)
  pool.withAcquire(r):
    result = (await r.sRem(followingKey(), name)) == 1

proc getFollowingList*(): Future[seq[string]] {.async.} =
  pool.withAcquire(r):
    let members = await r.sMembers(followingKey())
    result = @[]
    for m in members:
      if m.len > 0:
        result.add(m)

proc getListNames*(): Future[seq[string]] {.async.} =
  pool.withAcquire(r):
    let names = await r.sMembers(listsKey())
    result = @["default"]
    for n in names:
      if n.len > 0 and n != "default":
        result.add(n)

proc createList*(name: string): Future[bool] {.async.} =
  if name.len == 0 or name == "default": return false
  pool.withAcquire(r):
    discard await r.sAdd(listsKey(), name)
    result = true

proc deleteList*(name: string): Future[bool] {.async.} =
  if name.len == 0 or name == "default": return false
  pool.withAcquire(r):
    discard await r.sRem(listsKey(), name)
    discard await r.del(listKey(name))
    result = true

proc renameList*(oldName, newName: string): Future[bool] {.async.} =
  if oldName.len == 0 or newName.len == 0: return false
  if oldName == "default" or newName == "default": return false
  if oldName == newName: return true
  pool.withAcquire(r):
    let members = await r.sMembers(listKey(oldName))
    for m in members:
      if m.len > 0:
        discard await r.sAdd(listKey(newName), m)
    discard await r.sRem(listsKey(), oldName)
    discard await r.sAdd(listsKey(), newName)
    discard await r.del(listKey(oldName))
    result = true

proc addToList*(name, username: string): Future[bool] {.async.} =
  if username.len == 0: return false
  let lname = toLower(username)
  pool.withAcquire(r):
    result = (await r.sAdd(listKey(name), lname)) >= 1

proc removeFromList*(name, username: string): Future[bool] {.async.} =
  if username.len == 0: return false
  let lname = toLower(username)
  pool.withAcquire(r):
    result = (await r.sRem(listKey(name), lname)) >= 1

proc getListMembers*(name: string): Future[seq[string]] {.async.} =
  pool.withAcquire(r):
    let members = await r.sMembers(listKey(name))
    result = @[]
    for m in members:
      if m.len > 0:
        result.add(m)

proc isInList*(name, username: string): Future[bool] {.async.} =
  if username.len == 0: return false
  let lname = toLower(username)
  pool.withAcquire(r):
    result = await r.sIsMember(listKey(name), lname)

proc getUserLists*(username: string): Future[seq[string]] {.async.} =
  if username.len == 0: return @[]
  let lname = toLower(username)
  let allLists = await getListNames()
  result = @[]
  for listName in allLists:
    let inList = await isInList(listName, lname)
    if inList:
      result.add(listName)

proc storeUserTweets*(username: string; tweets: seq[Tweet]; retention: int) {.async.} =
  let
    key = username.timelineKey
    cutoff = getTime().toUnix() - retention
  for tweet in tweets:
    if tweet.isNil or tweet.id == 0: continue
    await cache(tweet, retention)
    pool.withAcquire(r):
      dawait r.zadd(key, tweet.time.toTime.toUnix.float, $tweet.id)
  pool.withAcquire(r):
    dawait r.zremrangebyscore(key, "-inf", "(" & $cutoff)
    dawait r.expire(key, retention)

proc getUserTimelineEntries*(username: string; maxScore: int64; limit: int;
                             minScore = 0'i64): Future[seq[(int64, int64)]] {.async.} =
  pool.withAcquire(r):
    let items = await r.zrevrangebyscore(username.timelineKey, $maxScore, $minScore,
                                         withScores=true, limit=true, limitCount=limit)
    var i = 0
    while i + 1 < items.len:
      try:
        result.add (parseFloat(items[i + 1]).int64, parseBiggestInt(items[i]).int64)
      except ValueError:
        discard
      i += 2

proc countUserTimeline*(username: string): Future[int] {.async.} =
  pool.withAcquire(r):
    result = await r.zcard(username.timelineKey)

proc getUserState*(username: string): Future[Table[string, string]] {.async.} =
  pool.withAcquire(r):
    result = await r.hGetAll(username.userStateKey)

proc setUserState*(username: string; fields: seq[(string, string)]) {.async.} =
  if fields.len == 0: return
  pool.withAcquire(r):
    for (field, value) in fields:
      dawait r.hSet(username.userStateKey, field, value)
    dawait r.expire(username.userStateKey, userStateTtl)

proc getSessionHealth*(id: int64): Future[Table[string, string]] {.async.} =
  pool.withAcquire(r):
    result = await r.hGetAll(id.sessionHealthKey)

proc setSessionHealth*(id: int64; fields: seq[(string, string)]) {.async.} =
  pool.withAcquire(r):
    for (field, value) in fields:
      dawait r.hSet(id.sessionHealthKey, field, value)
    dawait r.expire(id.sessionHealthKey, userStateTtl)

proc tryEditionLock*(ttl: int): Future[bool] {.async.} =
  pool.withAcquire(r):
    result = await r.setNX(editionLockKey(), $getTime().toUnix())
    var needsTtl = result
    if not needsTtl:
      let remaining = await r.ttl(editionLockKey())
      needsTtl = remaining == -1
    if needsTtl:
      discard await r.expire(editionLockKey(), ttl)

proc releaseEditionLock*() {.async.} =
  pool.withAcquire(r):
    dawait r.del(editionLockKey())

proc saveEdition*(id, data: string; publishedAt: int64; retention: int) {.async.} =
  pool.withAcquire(r):
    dawait r.setEx(id.editionKey, retention + 24 * 60 * 60, compress(data))
    dawait r.zadd(editionsKey(), publishedAt.float, id)
    dawait r.zremrangebyscore(editionsKey(), "-inf", "(" & $(publishedAt - retention))

proc getEditionData*(id: string): Future[string] {.async.} =
  let data = await get(id.editionKey)
  if data != redisNil and data.len > 0:
    try: result = uncompress(data)
    except: discard

proc getEditionIds*(limit: int): Future[seq[string]] {.async.} =
  pool.withAcquire(r):
    let ids = await r.zrevrange(editionsKey(), "0", $(limit - 1))
    for id in ids:
      if id.len > 0:
        result.add id

proc clearFollowingList*() {.async.} =
  pool.withAcquire(r):
    discard await r.del(followingKey())
