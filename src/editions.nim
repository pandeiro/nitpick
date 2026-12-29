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

  FetchOutcome = enum
    fetchedOk, knownUnavailable, softEmpty, softUnresolved

  RunState = ref object
    ring: seq[int64]
    floor: int64
    queues: Table[int64, seq[string]]
    running: HashSet[int64]
    workers: seq[Future[void]]
    plannedPages: Table[string, int]
    deltas: Table[string, int]
    probeCounts: Table[string, int]
    probedAt: Table[string, int64]
    predictedUnchanged: HashSet[string]
    hwBefore: Table[string, int64]
    fetched: HashSet[string]
    soft: Table[int64, SoftTracker]
    unavailable: seq[string]
    missing: seq[string]
    capped: seq[CappedUser]
    falseNegatives: seq[string]
    requests: Table[int64, int]
    assigned: Table[int64, int]

const
  strikesToBench = 3
  softStreakLimit = 3
  probeBatchSize = 50
  manualCooldown = 60 * 60
  overdueGrace = 60 * 60
  lockTtl = 3 * 60 * 60
  unavailableRecheck = 24 * 60 * 60
  storedCursorPrefix* = "stored:"

var
  cfg: Config
  health = initTable[int64, SessionHealth]()
  editionTimes: seq[(int, int)]
  schedulerStart: int64
  nextTargetAt: int64
  runningSince: int64
  lastManualRun: int64
  latest: Option[Edition]

proc retention(): int = cfg.editionRetentionDays * 24 * 60 * 60

proc historyLimit(): int = cfg.editionMaxPages * 20 + 40

proc nowUnix(): int64 = getTime().toUnix

proc toInt64(s: string): int64 =
  try: parseBiggestInt(s).int64
  except ValueError: 0'i64

proc probeMode(): ProbeMode = parseProbeMode(cfg.editionProbeMode)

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

proc saveHealth() {.async.} =
  var ids: seq[int64]
  for id in health.keys:
    ids.add id
  for id in ids:
    let h = health[id]
    await setSessionHealth(id, @[("strikes", $h.strikes),
                                 ("benchedEditions", $h.benchedEditions),
                                 ("lastSuccessAt", $h.lastSuccessAt)])

proc loadPersisted() {.async.} =
  for id in sessionIds():
    let s = await getSessionHealth(id)
    if s.len > 0:
      health[id] = SessionHealth(strikes: toInt64(s.getOrDefault("strikes")).int,
                                 benchedEditions: toInt64(s.getOrDefault("benchedEditions")).int,
                                 lastSuccessAt: toInt64(s.getOrDefault("lastSuccessAt")))
  discard await latestEdition()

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

proc strike(sid: int64; reason: string) =
  var h = health.getOrDefault(sid)
  inc h.strikes
  warn "[editions] Session ", sid, " strike ", h.strikes, "/", strikesToBench, ": ", reason
  if h.strikes >= strikesToBench:
    h.benchedEditions = 2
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
    await pace(sid, userUrl(user))
    countRequest(sid, state)
    result = await getUserId(user, sid)

proc fetchUser(state: RunState; sid: int64; user: string): Future[FetchOutcome] {.async.} =
  let userState = await getUserState(user)
  let unavailableAt = toInt64(userState.getOrDefault("unavailableAt", "0"))
  if unavailableAt > 0 and nowUnix() - unavailableAt < unavailableRecheck:
    return knownUnavailable

  let uid = await cachedUserId(user, sid, state)
  if uid.len == 0 or uid == "suspended":
    return softUnresolved

  let
    hw = toInt64(userState.getOrDefault("hw", "0"))
    hwEff = if hw == 0: snowflakeAt(state.floor) else: hw
    maxPages = if hw == 0: 1 else: state.plannedPages.getOrDefault(user, cfg.editionMaxPages)
    probedAt = state.probedAt.getOrDefault(user, 0)

  var
    cursor = ""
    newest = hw
    caughtUp = false
    stored = 0
    newBeforeProbe = false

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
        return softEmpty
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
      if hw != 0 and t.id > hw and snowflakeTime(t.id) <= probedAt:
        newBeforeProbe = true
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

  if user in state.predictedUnchanged and newBeforeProbe:
    state.falseNegatives.add user

  state.hwBefore[user] = hwEff
  var fields = @[("hw", $newest), ("hwPrev", $hwEff), ("fetchedAt", $nowUnix()),
                 ("session", $sid), ("unavailableAt", "0")]
  if user in state.probeCounts:
    fields.add ("statusesCount", $state.probeCounts[user])
  await setUserState(user, fields)
  state.fetched.incl user
  return fetchedOk

proc confirmUnavailable(state: RunState; users: seq[string]) {.async.} =
  for user in users:
    state.unavailable.add user
    await setUserState(user, @[("unavailableAt", $nowUnix())])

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
        case await state.fetchUser(sid, user)
        of fetchedOk:
          success(sid)
          await state.confirmUnavailable(state.soft.mgetOrPut(sid, SoftTracker()).confirmSoft())
        of knownUnavailable:
          state.unavailable.add user
        of softEmpty, softUnresolved:
          let failed = state.soft.mgetOrPut(sid, SoftTracker()).recordSoft(user, softStreakLimit)
          if failed.len > 0:
            strike(sid, $failed.len & " accounts in a row returned nothing")
            state.missing.add failed
      except CatchableError as e:
        state.missing.add user
        if e.isSessionFault:
          strike(sid, "@" & user & ": " & e.msg)
        else:
          error "[editions] @", user, ": ", e.name, ": ", e.msg
    await state.confirmUnavailable(state.soft.mgetOrPut(sid, SoftTracker()).confirmSoft())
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
      let sentAt = nowUnix()
      let counts = await getUsersStatusCounts(batch, sid)
      if counts.len == 0:
        strike(sid, "probe returned no users")
        continue
      success(sid)
      for uid, count in counts:
        let user = idToUser[uid]
        state.probeCounts[user] = count
        state.probedAt[user] = sentAt
    except CatchableError as e:
      if e.isSessionFault:
        strike(sid, "probe: " & e.msg)
      else:
        error "[editions] probe: ", e.name, ": ", e.msg

proc planUser(state: RunState; user: string; mode: ProbeMode): Future[bool] {.async.} =
  if user notin state.probeCounts:
    return true
  let
    s = await getUserState(user)
    previous = s.getOrDefault("statusesCount", "")
    fetchedAt = toInt64(s.getOrDefault("fetchedAt", "0"))
  if previous.len == 0:
    return true
  let delta = state.probeCounts[user] - toInt64(previous).int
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
  for (_, id) in await getUserTimelineEntries(user, int64.high, historyLimit()):
    ids.add id
  result = await getCachedTweets(ids)

proc markUnfetched(state: RunState; users: seq[string]) {.async.} =
  for user in users:
    if user in state.fetched: continue
    let s = await getUserState(user)
    let hw = s.getOrDefault("hw", "")
    if hw.len > 0:
      await setUserState(user, @[("hwPrev", hw)])

proc buildOverview(edition: Edition; state: RunState; users: seq[string];
                   prev: Option[Edition]): Future[Edition] {.async.} =
  result = edition
  template e: untyped = result
  var
    newByUser = initTable[string, seq[Tweet]]()
    history = initTable[string, seq[int]]()
    counts = initTable[string, int]()
  for user in users:
    let tweets = await loadUserTweets(user)
    var hist: seq[int]
    for t in tweets:
      if t.retweet.isNone:
        hist.add t.engagement
      if user in state.fetched and t.id > state.hwBefore.getOrDefault(user, int64.high):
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

proc buildEdition(edition: Edition; target: Time): Future[Edition] {.async.} =
  var e = edition
  let
    prev = await latestEdition()
    mode = probeMode()
    users = await getAllUsers()
    ring = sessionIds()
  e.totalAccounts = users.len
  e.windowStart = if prev.isSome: prev.get.publishedAt else: target.toUnix - 24 * 60 * 60

  for id in ring:
    var h = health.getOrDefault(id)
    if h.benchedEditions > 0:
      dec h.benchedEditions
      if h.benchedEditions == 0:
        h.strikes = 0
    h.lastRequestAt = 0
    health[id] = h

  let state = RunState(ring: ring, floor: target.toUnix - 24 * 60 * 60)
  var perSession = initOrderedTable[int64, seq[string]]()
  for user in users:
    let sid = assignSession(user, ring, benchedSet(ring))
    if sid == 0:
      state.missing.add user
    else:
      perSession.mgetOrPut(sid, @[]).add user

  info "[editions] Starting ", e.id, " (", e.slot, "): ", users.len, " accounts across ",
    perSession.len, " sessions, probe ", mode

  if mode != probeOff:
    var probes: seq[Future[void]]
    for sid, sessionUsers in perSession:
      probes.add state.probe(sid, sessionUsers)
    await all(probes)

  for sid, sessionUsers in perSession:
    var queue: seq[string]
    for user in sessionUsers:
      var wanted = mode == probeOff
      if not wanted:
        wanted = await state.planUser(user, mode)
      if wanted:
        queue.add user
      else:
        inc e.skipped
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

  await state.markUnfetched(users)

  e.fetched = state.fetched.len
  e.missing = state.missing.sorted
  e.unavailable = state.unavailable.sorted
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
  return e

proc publish(e: Edition) {.async.} =
  latest = some(e)
  await saveEdition(e.id, e.toJsonString, e.publishedAt, retention())

proc runEdition*(target: Time; slot: string) {.async.} =
  var
    e = Edition(id: editionId(target), slot: slot, target: target.toUnix,
                startedAt: nowUnix(), probe: ProbeSummary(mode: $probeMode()))
    failure = ""
    locked = false
  try:
    locked = await tryEditionLock(lockTtl)
  except CatchableError as err:
    failure = "could not take the edition lock: " & err.msg
  if not locked and failure.len == 0:
    warn "[editions] Another edition is running, skipping ", slot
    return
  runningSince = nowUnix()
  if locked:
    try:
      e = await buildEdition(e, target)
    except CatchableError as err:
      failure = $err.name & ": " & err.msg

  if failure.len > 0:
    error "[editions] Edition ", e.id, " failed: ", failure
    e.status = "failed"
    e.error = failure
  e.publishedAt = nowUnix()
  try:
    await publish(e)
    info "[editions] Published ", e.id, " (", e.status, "): ", e.tweets, " new tweets from ",
      e.accounts, " accounts, ", e.fetched, "/", e.totalAccounts, " fetched, ",
      e.skipped, " unchanged, ", e.requests, " requests"
  except CatchableError as err:
    error "[editions] Could not save edition ", e.id, ": ", err.msg

  try:
    await saveHealth()
    if locked:
      await releaseEditionLock()
  except CatchableError as err:
    error "[editions] Could not save session health or release lock: ", err.msg
  runningSince = 0

proc estimateSeconds(slot: string): Future[int] {.async.} =
  var perSession = 0
  for e in await listEditions():
    if e.slot == slot and e.status != "failed":
      for s in e.sessions:
        perSession = max(perSession, s.requests)
      break
  if perSession == 0:
    let ring = sessionIds()
    perSession = ((await getAllUsers()).len + max(1, ring.len) - 1) div max(1, ring.len)
  estimatedDuration(perSession, cfg.editionMinGapSeconds, cfg.editionMaxGapSeconds,
                    cfg.editionPaceMultiplier)

proc sleepUntil(t: Time) {.async.} =
  while true:
    let remaining = (t - getTime()).inMilliseconds
    if remaining <= 0: return
    await sleepAsync(min(remaining, 60_000).int)

proc schedulerLoop() {.async.} =
  while true:
    try:
      let
        target = nextTarget(getTime(), editionTimes)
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

proc validateConfig(): string =
  if cfg.editionMinGapSeconds < 0 or cfg.editionMinGapSeconds > cfg.editionMaxGapSeconds:
    return "minGapSeconds must be between 0 and maxGapSeconds"
  if cfg.editionPaceMultiplier <= 0:
    return "paceMultiplier must be positive"
  if cfg.editionMaxPages < 1:
    return "maxPages must be at least 1"
  if cfg.editionRetentionDays < 1:
    return "retentionDays must be at least 1"
  if cfg.editionJitterMinutes < 0 or cfg.editionBufferMinutes < 0:
    return "jitterMinutes and bufferMinutes must not be negative"
  try:
    editionTimes = parseEditionTimes(cfg.editionTimes)
  except ValueError as e:
    return e.msg
  if editionTimes.len == 0:
    return "times must list at least one edition time"

proc initEditions*(config: Config) =
  cfg = config
  randomize()
  let invalid = validateConfig()
  if invalid.len > 0:
    error "[editions] Invalid [Editions] config: ", invalid
    quit 1
  waitFor loadPersisted()
  if not cfg.editionsEnabled:
    info "[editions] Scheduler disabled ([Editions] enabled = false)"
    return
  schedulerStart = nowUnix()
  asyncCheck schedulerLoop()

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

proc editionsOverdue(): bool =
  let latestTarget = if latest.isSome: latest.get.target else: 0'i64
  editionOverdue(getTime(), editionTimes, overdueGrace, latestTarget, schedulerStart)

proc editionsHealthy*(): bool =
  if not cfg.editionsEnabled:
    return true
  if latest.isSome and latest.get.status == "failed":
    return false
  if editionsOverdue():
    return false
  let ring = sessionIds()
  ring.len == 0 or benchedSet(ring).len < ring.len

proc editionsHealthJson*(): JsonNode =
  var sessions = newJArray()
  for id in sessionIds():
    let h = health.getOrDefault(id)
    let state =
      if not sessionAlive(id): "invalid"
      elif h.benchedEditions > 0: "benched"
      else: "active"
    sessions.add %*{"id": $id, "state": state, "strikes": h.strikes,
                    "last_success_at": h.lastSuccessAt,
                    "requests_today": (if h.requestDay == now().format("yyyy-MM-dd"): h.requestsToday else: 0)}
  var last = newJNull()
  if latest.isSome:
    let e = latest.get
    last = %*{"id": e.id, "status": e.status, "error": e.error,
              "published_at": e.publishedAt,
              "false_negatives": e.probe.falseNegatives.len}
  %*{
    "healthy": editionsHealthy(),
    "enabled": cfg.editionsEnabled,
    "overdue": cfg.editionsEnabled and editionsOverdue(),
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

proc editionNewIds*(timeline: Timeline): Future[seq[int64]] {.async.} =
  var marks = initTable[string, int64]()
  for thread in timeline.content:
    for t in thread:
      if t.isNil or t.user.username.len == 0: continue
      let user = t.user.username.toLowerAscii
      if user notin marks:
        let userState = await getUserState(user)
        let mark = toInt64(userState.getOrDefault("hwPrev", "0"))
        marks[user] = if mark == 0: int64.high else: mark
      if t.id > marks[user]:
        result.add t.id

proc getStoredProfile*(username, cursor: string; limit = 20): Future[Option[Profile]] {.async.} =
  let user = await getCachedUser(username, fetch=false)
  if user.id.len == 0: return
  let
    before = if cursor.startsWith(storedCursorPrefix):
               decodeCursor(cursor[storedCursorPrefix.len .. ^1])
             else: (0'i64, 0'i64)
    maxScore = if before.time > 0: before.time else: int64.high
  var entries: seq[FeedEntry]
  for (time, id) in await getUserTimelineEntries(username, maxScore, limit + 20):
    entries.add (time, id)
  let page = mergeFeedEntries(@[entries], before, limit)
  if page.entries.len == 0 and cursor.len == 0: return
  var
    ids: seq[int64]
    profile = Profile(user: user, tweets: Timeline(beginning: cursor.len == 0,
                                                   query: Query(fromUser: @[username])))
  for e in page.entries:
    ids.add e.id
  for t in await getCachedTweets(ids):
    profile.tweets.content.add @[t]
  if page.more:
    profile.tweets.bottom = storedCursorPrefix & encodeCursor(page.entries[^1])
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
    let n = toInt64(id)
    if n == 0: continue
    let t = await getCachedTweet(n, fetch=false)
    if not t.isNil:
      result[id] = t
