# SPDX-License-Identifier: AGPL-3.0-only
import std/[asyncdispatch, times, tables, sets, random, json, logging, strutils, options, algorithm]
import types, api, auth, redis_cache, editions_core, llm

export editions_core

type
  SessionHealth = object
    strikes: int
    benchedEditions: int
    lastSuccessAt: int64
    requestDay: string
    requestsToday: int
    lastRequestAt: float

  RunState = ref object
    ring: seq[int64]
    queues: Table[int64, seq[string]]
    running: HashSet[int64]
    workers: seq[Future[void]]
    plannedPages: Table[string, int]
    deltas: Table[string, int]
    probeCounts: Table[string, int]
    predictedUnchanged: HashSet[string]
    hwBefore: Table[string, int64]
    fetched: HashSet[string]
    missing: seq[string]
    capped: seq[CappedUser]
    falseNegatives: seq[string]
    requests: Table[int64, int]
    assigned: Table[int64, int]

const
  strikesToBench = 3
  probeBatchSize = 50
  manualCooldown = 60 * 60
  overdueGrace = 60 * 60
  statsHistory = 50

var
  cfg: Config
  health = initTable[int64, SessionHealth]()
  nextTargetAt: int64
  runningSince: int64
  lastManualRun: int64
  latest: Option[Edition]

proc retention(): int = cfg.editionRetentionDays * 24 * 60 * 60

proc nowUnix(): int64 = getTime().toUnix

proc probeMode(): ProbeMode = parseProbeMode(cfg.editionProbeMode)

proc activeRing(): seq[int64] =
  result = sessionIds()
  if cfg.editionActiveSessions > 0 and result.len > cfg.editionActiveSessions:
    result.setLen cfg.editionActiveSessions

proc benchedSet(ring: seq[int64]): HashSet[int64] =
  for id in ring:
    if not sessionAlive(id) or health.getOrDefault(id).benchedEditions > 0:
      result.incl id

proc getAllUsers*(): Future[seq[string]] {.async.} =
  var seen = initHashSet[string]()
  for listName in await getListNames():
    for user in await getListMembers(listName):
      if user.len > 0 and not seen.containsOrIncl(user):
        result.add user

proc getEdition*(id: string): Future[Option[Edition]] {.async.} =
  let data = await getEditionData(id)
  if data.len > 0:
    let e = parseEdition(data)
    if e.id.len > 0:
      return some(e)

proc latestEdition*(): Future[Option[Edition]] {.async.} =
  if latest.isNone:
    let ids = await getEditionIds(1)
    if ids.len > 0:
      latest = await getEdition(ids[0])
  return latest

proc listEditions*(): Future[seq[Edition]] {.async.} =
  for id in await getEditionIds(cfg.editionRetentionDays * 3 + 3):
    let e = await getEdition(id)
    if e.isSome:
      result.add e.get

proc nextEditionAt*(): int64 = nextTargetAt

proc countRequest(sid: int64; state: RunState) =
  var h = health.getOrDefault(sid)
  let day = now().format("yyyy-MM-dd")
  if h.requestDay != day:
    h.requestDay = day
    h.requestsToday = 0
  inc h.requestsToday
  h.lastRequestAt = epochTime()
  health[sid] = h
  state.requests[sid] = state.requests.getOrDefault(sid) + 1

proc pace(sid: int64; req: ApiReq) {.async.} =
  let last = health.getOrDefault(sid).lastRequestAt
  if last > 0:
    let
      gap = rand(cfg.editionMinGapSeconds.float .. cfg.editionMaxGapSeconds.float) *
            cfg.editionPaceMultiplier
      wait = last + gap - epochTime()
    if wait > 0:
      await sleepAsync(int(wait * 1000))
  let rateWait = sessionRateWait(sid, req)
  if rateWait > 0:
    warn "[editions] Session ", sid, " near its rate limit, pausing ", rateWait, "s"
    await sleepAsync(rateWait * 1000)

proc strike(sid: int64; reason: string): bool =
  var h = health.getOrDefault(sid)
  inc h.strikes
  warn "[editions] Session ", sid, " strike ", h.strikes, "/", strikesToBench, ": ", reason
  if h.strikes >= strikesToBench:
    h.benchedEditions = 2
    result = true
    error "[editions] Session ", sid, " benched for this edition and the next"
  health[sid] = h

proc success(sid: int64) =
  var h = health.getOrDefault(sid)
  h.strikes = 0
  h.lastSuccessAt = nowUnix()
  health[sid] = h

proc cachedUserId(user: string; sid: int64; state: RunState): Future[string] {.async.} =
  result = await getCachedUserId(user)
  if result.len == 0:
    await pace(sid, userTweetsUrl("0", ""))
    countRequest(sid, state)
    result = await getUserId(user, sid)

proc fetchUser(state: RunState; sid: int64; user: string): Future[bool] {.async.} =
  let uid = await cachedUserId(user, sid, state)
  if uid == "suspended":
    state.fetched.incl user
    return true
  if uid.len == 0:
    raise newException(ValueError, "could not resolve user id")

  let
    userState = await getUserState(user)
    hw = try: parseBiggestInt(userState.getOrDefault("hw", "0")).int64
         except ValueError: 0'i64
    maxPages = if hw == 0: 1 else: state.plannedPages.getOrDefault(user, cfg.editionMaxPages)

  state.hwBefore[user] = hw
  var
    cursor = ""
    newest = hw
    caughtUp = false
    stored = 0

  for page in 1 .. maxPages:
    let req = userTweetsUrl(uid, cursor)
    await pace(sid, req)
    countRequest(sid, state)
    let profile = await getGraphUserTweets(uid, TimelineKind.tweets, cursor, user, sid)
    var tweets: seq[Tweet]
    for thread in profile.tweets.content:
      for t in thread:
        if not t.isNil and t.id != 0:
          tweets.add t
    if tweets.len == 0:
      if page == 1:
        return false
      caughtUp = true
      break

    await storeUserTweets(user, tweets, retention())
    stored += tweets.len
    if page == 1:
      for t in tweets:
        if t.retweet.isNone and t.user.username.toLowerAscii == user and t.user.id.len > 0:
          await cache(t.user, retention())
          break

    for t in tweets:
      newest = max(newest, t.id)
    var lastMax = 0'i64
    for t in profile.tweets.content[^1]:
      lastMax = max(lastMax, t.id)
    if isCaughtUp(lastMax, hw, profile.tweets.bottom.len > 0):
      caughtUp = true
      break
    cursor = profile.tweets.bottom

  if not caughtUp:
    let delta = state.deltas.getOrDefault(user, 0)
    state.capped.add CappedUser(username: user, estMissed: max(0, delta - stored))

  if user in state.predictedUnchanged and newest > hw and hw != 0:
    state.falseNegatives.add user

  var fields = @[("hw", $newest), ("fetchedAt", $nowUnix()), ("session", $sid)]
  if user in state.probeCounts:
    fields.add ("statusesCount", $state.probeCounts[user])
  await setUserState(user, fields)
  state.fetched.incl user
  return true

proc redistribute(state: RunState; users: seq[string])

proc worker(state: RunState; sid: int64) {.async.} =
  state.running.incl sid
  try:
    while state.queues.getOrDefault(sid).len > 0:
      if sid in benchedSet(state.ring):
        let rest = state.queues[sid]
        state.queues[sid] = @[]
        state.redistribute(rest)
        break
      let user = state.queues[sid][0]
      state.queues[sid].delete(0)
      try:
        if await state.fetchUser(sid, user):
          success(sid)
        else:
          discard strike(sid, "empty timeline for @" & user)
          state.missing.add user
      except CatchableError as e:
        discard strike(sid, "@" & user & ": " & e.msg)
        state.missing.add user
  finally:
    state.running.excl sid

proc redistribute(state: RunState; users: seq[string]) =
  let benched = benchedSet(state.ring)
  for user in users:
    let target = assignSession(user, state.ring, benched)
    if target == 0:
      state.missing.add user
      continue
    state.queues.mgetOrPut(target, @[]).add user
    state.assigned[target] = state.assigned.getOrDefault(target) + 1
    if target notin state.running:
      state.workers.add worker(state, target)

proc probe(state: RunState; sid: int64; users: seq[string]) {.async.} =
  var
    idToUser = initTable[string, string]()
    ids: seq[string]
  for user in users:
    let uid = await getCachedUserId(user)
    if uid.len > 0 and uid != "suspended":
      idToUser[uid] = user
      ids.add uid
  var i = 0
  while i < ids.len:
    let batch = ids[i ..< min(i + probeBatchSize, ids.len)]
    i += probeBatchSize
    try:
      await pace(sid, usersByIdsUrl(batch))
      countRequest(sid, state)
      let counts = await getUsersStatusCounts(batch, sid)
      if counts.len == 0:
        discard strike(sid, "probe returned no users")
        continue
      success(sid)
      for uid, count in counts:
        let user = idToUser[uid]
        state.probeCounts[user] = count
    except CatchableError as e:
      discard strike(sid, "probe: " & e.msg)

proc planUser(state: RunState; user: string; mode: ProbeMode): Future[bool] {.async.} =
  if user notin state.probeCounts:
    return true
  let
    s = await getUserState(user)
    previous = s.getOrDefault("statusesCount", "")
    fetchedAt = try: parseBiggestInt(s.getOrDefault("fetchedAt", "0")).int64
                except ValueError: 0'i64
  if previous.len == 0:
    return true
  let delta = state.probeCounts[user] - (try: parseInt(previous) except ValueError: 0)
  state.deltas[user] = delta
  if delta == 0:
    state.predictedUnchanged.incl user
  if mode == probeShadow:
    return true
  let pages = pagesFromDelta(delta, cfg.editionMaxPages)
  if pages > 0:
    state.plannedPages[user] = pages
    return true
  return nowUnix() - fetchedAt >= 24 * 60 * 60

proc loadUserTweets(user: string): Future[seq[Tweet]] {.async.} =
  var ids: seq[int64]
  for (_, id) in await getUserTimelineEntries(user, int64.high, statsHistory):
    ids.add id
  result = await getCachedTweets(ids)

proc buildOverview(edition: Edition; state: RunState; users: seq[string];
                   prev: Option[Edition]): Future[Edition] {.async.} =
  result = edition
  template e: untyped = result
  var
    newByUser = initTable[string, seq[Tweet]]()
    history = initTable[string, seq[int]]()
    counts = initTable[string, int]()
  let floor = e.target - 24 * 60 * 60
  for user in users:
    let
      tweets = await loadUserTweets(user)
      hw = state.hwBefore.getOrDefault(user, -1)
    var hist: seq[int]
    for t in tweets:
      if t.retweet.isNone:
        hist.add t.engagement
      let isNew = if user notin state.fetched: false
                  elif hw > 0: t.id > hw
                  elif hw == 0: t.time.toTime.toUnix >= floor
                  else: false
      if isNew:
        newByUser.mgetOrPut(user, @[]).add t
    history[user] = hist
    counts[user] = newByUser.getOrDefault(user).len
    e.tweets += counts[user]
    if counts[user] > 0:
      inc e.accounts

  e.busiest = topByCount(counts, 5)

  var userLists = initTable[string, seq[string]]()
  for listName in await getListNames():
    let members = await getListMembers(listName)
    var
      summary = ListSummary(name: listName)
      scored: seq[(float, Tweet)]
    for m in members:
      userLists.mgetOrPut(m, @[]).add listName
      let tweets = newByUser.getOrDefault(m)
      summary.newCount += tweets.len
      if tweets.len > 0:
        inc summary.activeAccounts
      for t in tweets:
        if t.retweet.isNone:
          scored.add (t.relativeEngagement(history.getOrDefault(m)), t)
    scored.sort(proc (a, b: (float, Tweet)): int = cmp(b[0], a[0]))
    for i in 0 ..< min(3, scored.len):
      summary.topTweetIds.add $scored[i][1].id
    e.lists.add summary

  if not cfg.llmEnabled:
    return
  if e.tweets == 0:
    e.topicsError = "no new tweets"
    return
  var items: seq[LlmItem]
  for user, tweets in newByUser:
    for t in tweets:
      items.add LlmItem(tweet: t, lists: userLists.getOrDefault(user),
                        score: t.relativeEngagement(history.getOrDefault(user)))
  let
    input = buildLlmInput(items, cfg.llmMaxInputTokens)
    previous = if cfg.llmIncludePreviousSummary and prev.isSome: previousSummary(prev.get) else: ""
    (topics, err) = await generateTopics(cfg, input, previous, "nitpick-" & e.id)
  e.topics = topics
  e.topicsError = err

proc runEdition*(target: Time; slot: string) {.async.} =
  if not await tryEditionLock(2 * 60 * 60):
    warn "[editions] Another edition is running, skipping ", slot
    return
  runningSince = nowUnix()
  try:
    let
      prev = await latestEdition()
      mode = probeMode()
      users = await getAllUsers()
      ring = activeRing()
    var e = Edition(id: editionId(target), slot: slot, target: target.toUnix,
                    startedAt: nowUnix(), totalAccounts: users.len,
                    windowStart: if prev.isSome: prev.get.publishedAt
                                 else: target.toUnix - 24 * 60 * 60,
                    probe: ProbeSummary(mode: $mode))

    for id in ring:
      var h = health.getOrDefault(id)
      if h.benchedEditions > 0:
        dec h.benchedEditions
        if h.benchedEditions == 0:
          h.strikes = 0
      h.lastRequestAt = 0
      health[id] = h

    let state = RunState(ring: ring)
    var perSession = initOrderedTable[int64, seq[string]]()
    for user in users:
      let sid = assignSession(user, ring, benchedSet(ring))
      if sid == 0:
        state.missing.add user
      else:
        perSession.mgetOrPut(sid, @[]).add user

    info "[editions] Starting ", e.id, " (", slot, "): ", users.len, " accounts across ",
      perSession.len, " sessions, probe ", mode

    if mode != probeOff:
      var probes: seq[Future[void]]
      for sid, sessionUsers in perSession:
        probes.add state.probe(sid, sessionUsers)
      await all(probes)

    for sid, sessionUsers in perSession:
      var queue: seq[string]
      for user in sessionUsers:
        if mode == probeOff or await state.planUser(user, mode):
          queue.add user
      queue.shuffle()
      state.queues[sid] = queue
      state.assigned[sid] = queue.len
    e.probe.predictedChanged = users.len - state.predictedUnchanged.len

    for sid in perSession.keys:
      state.workers.add worker(state, sid)
    while true:
      var pending = false
      for f in state.workers:
        if not f.finished:
          pending = true
          break
      if not pending: break
      await sleepAsync(1000)

    e.fetched = state.fetched.len
    e.missing = state.missing.sorted
    e.capped = state.capped
    e.probe.falseNegatives = state.falseNegatives
    for sid in ring:
      e.requests += state.requests.getOrDefault(sid)
      e.sessions.add SessionSummary(id: $sid, users: state.assigned.getOrDefault(sid),
                                    requests: state.requests.getOrDefault(sid),
                                    benched: sid in benchedSet(ring))

    e = await e.buildOverview(state, users, prev)

    e.status = if users.len > 0 and e.fetched == 0 and e.missing.len > 0: "failed"
               elif e.missing.len > 0: "partial"
               else: "complete"
    e.publishedAt = nowUnix()
    await saveEdition(e.id, e.toJsonString, e.publishedAt, retention())
    latest = some(e)
    info "[editions] Published ", e.id, " (", e.status, "): ", e.tweets, " new tweets from ",
      e.accounts, " accounts, ", e.fetched, "/", users.len, " fetched, ", e.requests, " requests"
  except CatchableError as err:
    error "[editions] Edition failed: ", err.msg
  finally:
    runningSince = 0
    await releaseEditionLock()

proc estimateSeconds(slot: string): Future[int] {.async.} =
  var perSession = 0
  for e in await listEditions():
    if e.slot == slot:
      for s in e.sessions:
        perSession = max(perSession, s.requests)
      break
  if perSession == 0:
    let ring = activeRing()
    perSession = ((await getAllUsers()).len + max(1, ring.len) - 1) div max(1, ring.len)
  estimatedDuration(perSession, cfg.editionMinGapSeconds, cfg.editionMaxGapSeconds,
                    cfg.editionPaceMultiplier)

proc sleepUntil(t: Time) {.async.} =
  while true:
    let remaining = (t - getTime()).inMilliseconds
    if remaining <= 0: return
    await sleepAsync(min(remaining, 60_000).int)

proc schedulerLoop(times: seq[(int, int)]) {.async.} =
  while true:
    try:
      let
        target = nextTarget(getTime(), times)
        slot = slotName(target.local.hour)
      nextTargetAt = target.toUnix
      let
        est = await estimateSeconds(slot)
        start = startTime(target, est, cfg.editionBufferMinutes * 60,
                          rand(cfg.editionJitterMinutes * 60))
      if start <= getTime():
        warn "[editions] Too late to start ", editionId(target), ", skipping to the next slot"
        await sleepUntil(target + initDuration(seconds = 1))
        continue
      info "[editions] Next edition ", editionId(target), " starts at ", start.local
      await sleepUntil(start)
      await runEdition(target, slot)
    except CatchableError as e:
      error "[editions] Scheduler error: ", e.msg
      await sleepAsync(60_000)

proc initEditions*(config: Config) =
  cfg = config
  randomize()
  if not cfg.editionsEnabled:
    info "[editions] Scheduler disabled ([Editions] enabled = false)"
    return
  asyncCheck schedulerLoop(parseEditionTimes(cfg.editionTimes))

proc triggerManualRun*(): string =
  if not cfg.editionsEnabled:
    return "editions are disabled"
  if runningSince > 0:
    return "an edition is already running"
  if nowUnix() - lastManualRun < manualCooldown:
    return "cooldown: try again in " & $((manualCooldown - (nowUnix() - lastManualRun)) div 60) & " min"
  lastManualRun = nowUnix()
  let target = getTime()
  asyncCheck runEdition(target, slotName(target.local.hour))
  ""

proc editionsHealthy*(): bool =
  if not cfg.editionsEnabled:
    return true
  if latest.isSome and latest.get.status == "failed":
    return false
  if nextTargetAt > 0 and nowUnix() > nextTargetAt + overdueGrace and
     (latest.isNone or latest.get.target < nextTargetAt):
    return false
  let ring = activeRing()
  ring.len == 0 or benchedSet(ring).len < ring.len

proc editionsHealthJson*(): JsonNode =
  let ring = activeRing()
  var sessions = newJArray()
  for id in sessionIds():
    let h = health.getOrDefault(id)
    let state =
      if not sessionAlive(id): "invalid"
      elif id notin ring: "inactive"
      elif h.benchedEditions > 0: "benched"
      else: "active"
    sessions.add %*{"id": $id, "state": state, "strikes": h.strikes,
                    "last_success_at": h.lastSuccessAt,
                    "requests_today": (if h.requestDay == now().format("yyyy-MM-dd"): h.requestsToday else: 0)}
  var last = newJNull()
  if latest.isSome:
    let e = latest.get
    last = %*{"id": e.id, "status": e.status, "published_at": e.publishedAt,
              "false_negatives": e.probe.falseNegatives.len}
  %*{
    "healthy": editionsHealthy(),
    "enabled": cfg.editionsEnabled,
    "running_since": runningSince,
    "next_target": nextTargetAt,
    "probe_mode": $probeMode(),
    "last": last,
    "sessions": sessions
  }

proc loadEntries(members: seq[string]; before: FeedEntry; limit: int): Future[seq[seq[FeedEntry]]] {.async.} =
  let maxScore = if before.time > 0: before.time else: int64.high
  for m in members:
    var entries: seq[FeedEntry]
    for (time, id) in await getUserTimelineEntries(m, maxScore, limit + 20):
      entries.add (time, id)
    result.add entries

proc getListTimeline*(listName, cursor: string; limit = 20): Future[Timeline] {.async.} =
  let
    members = await getListMembers(listName)
    before = decodeCursor(cursor)
    merged = mergeFeedEntries(await loadEntries(members, before, limit), before, limit)
    edition = await latestEdition()
  var ids: seq[int64]
  for e in merged.entries:
    ids.add e.id
  for t in await getCachedTweets(ids):
    result.content.add @[t]
  result.beginning = cursor.len == 0
  if merged.more and merged.entries.len > 0:
    result.bottom = encodeCursor(merged.entries[^1])
  result.followingCount = members.len
  result.sampledCount = members.len
  if edition.isSome:
    result.lastUpdated = edition.get.publishedAt
  await setPinnedStatus(result.content)

proc getStoredProfile*(username: string): Future[Option[Profile]] {.async.} =
  let user = await getCachedUser(username, fetch=false)
  if user.id.len == 0: return
  var ids: seq[int64]
  for (_, id) in await getUserTimelineEntries(username, int64.high, 20):
    ids.add id
  if ids.len == 0: return
  var profile = Profile(user: user, tweets: Timeline(beginning: true,
                                                     query: Query(fromUser: @[username])))
  for t in await getCachedTweets(ids):
    profile.tweets.content.add @[t]
  await setPinnedStatus(profile.tweets.content)
  return some(profile)

proc editionTweets*(e: Edition): Future[Table[string, Tweet]] {.async.} =
  var ids: seq[string]
  for t in e.topics:
    ids.add t.tweetIds
  for l in e.lists:
    ids.add l.topTweetIds
  for id in ids:
    if id in result: continue
    try:
      let t = await getCachedTweet(parseBiggestInt(id).int64, fetch=false)
      if not t.isNil:
        result[id] = t
    except ValueError:
      discard

