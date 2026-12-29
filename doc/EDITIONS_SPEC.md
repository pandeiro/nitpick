# Nitpick Editions — Spec

**Status:** Implemented (phases A–E; rollout per §11 pending) · **Date:** 2026-12-27
**Supersedes:** `doc/RFC-feed-refresher.md` (15-minute background refresher), the feed parts of `doc/FEED_DESIGN.md`

## 1. Summary

Nitpick stops polling continuously. Instead it publishes three **editions** a day, ready by
**8:30 AM, 12:00 PM and 6:00 PM New York time**. Each edition:
- fetches what every followed account posted since the previous edition, paced slowly across
  3 sessions;
- stores the results per user;
- computes an **overview**: what's new, by list, and what people are talking about (an LLM pass).

The home page shows that overview above the fold, then the feed. The goal is a calmer
three-times-a-day reading habit, at a small fraction of today's Twitter traffic, with no single
point of failure.

## 2. Background

- **Today's design:** the refresher polls about 142 users every 15 minutes on one session. That is
  about 13,600 timeline requests a day, sent in bursts of 48 requests over about 8 seconds.
- **The incident:** on 2026-12-26 the session was restricted, and every feed went blank an hour
  later (see `CHANGELOG.md`).
- **Storage problems:** feeds are stored as one capped list of tweet IDs per list, with an expiry.
  So list membership changes apply only after the next fetch, paging stops at 50 tweets, and an
  outage blanks everything.
- **Sessions now:** we have 3 new sessions. They were created on home wifi and from now on run only
  on the server. The old session is retired.

## 3. Goals

1. Three complete editions a day, on a fixed schedule, weekends included.
2. Roughly 25–45× fewer Twitter requests than today (§8), paced to look like a person browsing.
3. Losing one session degrades only that session's users, never the whole app, and it's visible
   immediately.
4. Per-user storage: list feeds are built when read, so membership changes apply immediately, and
   feeds page properly.
5. A home page overview of each edition, including an LLM summary of what people are talking about.

## 4. Non-goals

- Real-time freshness, fetching when someone visits, or a "refresh" button for users.
- Adapting each account's fetch frequency to its posting habits (modelling posting cadence).
- A permanent archive or full-text search. Retention is 7 days; pins (`/pinned`) remain the way to
  keep a tweet.
- Using Twitter's own following list or home timeline.
- Multiple users with separate state.

## 5. Decisions

| # | Topic | Decision |
|---|---|---|
| D1 | Schedule | 08:30, 12:00, 18:00 `America/New_York`, every day |
| D2 | Pages that call Twitter live | Tweet and profile pages serve stored data when we have it and fall back to a live fetch. Search stays live (a person has to run it). RSS is disabled in production. |
| D3 | Overview scope | All lists, grouped by list, on Home only |
| D4 | Retention | 7 days |
| D5 | Storage | Redis only (no SQLite, no search) |
| D6 | Timeline contents | Tweets and retweets; replies excluded (the current `UserWithProfileTweetsV2` behaviour) |
| D7 | Session rollout | Bring sessions online one at a time (§11); old session retired |
| D8 | Probe validation | Shadow mode on production sessions, after the rollout |
| D9 | Alerts | uptime-kuma watches `/.health` |
| D10 | LLM | OpenCode Go provider, DeepSeek V4.1 Flash; each topic cites tweet IDs |
| D11 | Switchover | Hard switch: the 15-minute refresher is deleted, not run in parallel |
| D12 | Page cap | At most 3 pages (about 60 tweets) per account per edition; anything beyond that is flagged as "capped" |
| D13 | Overview dismissal | Stored per browser (localStorage), keyed by edition ID; no server-side read state |
| D14 | "New" marker in feeds | Per tweet: newer than the author's high-water mark before the latest edition (`hwPrev`), the same rule the overview counts with |

**D2 / RSS:** RSS readers poll on their own timers, so they create Twitter traffic with no person
behind it. That is exactly the pattern this spec removes, so RSS is turned off
(`enableRSS = false`). Flag this if you rely on RSS.

## 6. User experience

### 6.1 Home page (`/`)

```
┌──────────────────────────────────────────────────────────────┐
│ ▾ Morning Edition · Sat Dec 27 · 6:00 PM → 8:30 AM            │
│   318 tweets from 71 accounts · 142/142 fetched · 1 capped    │
│                                                              │
│   Talked about                                               │
│   • Opus 5.6 refusals — several accounts report… [5 tweets]   │
│   • …                                                        │
│                                                              │
│   By list                                                    │
│   LLM (42 new) · Big Media (120 new) · Iran (31 new) · …       │
│     top tweets per list, ranked by engagement relative to    │
│     what that account usually gets                           │
│                                                              │
│   Busiest: @zerohedge 61 · @ap 34 · @afp 22 · …               │
└──────────────────────────────────────────────────────────────┘
  Default feed (newest first, new-in-this-edition tweets marked, paged)
  …
  Next edition ≈ 12:00 PM
```

- **Collapsing:** the overview is a server-rendered `<details open>` element. A small script hides
  it when `localStorage["nitpick.overview.dismissed"]` equals the latest edition's ID. It opens
  again automatically when a newer edition is published. Without JavaScript it is always open.
- **Partial editions:** the overview says so ("139/142 fetched; missing: …").
- **Between editions:** nothing is fetched. The footer shows when the next edition is due.

### 6.2 List feeds (`/?list=<name>`)

- **No overview here.** Just the list's feed, built from the members' stored timelines.
- **Paging:** cursor-based, covering the 7-day window.
- **"New" marker:** tweets fetched as new in the latest edition get an accent edge (D14).

### 6.3 Tweet and profile pages (D2)

- **`/@name/status/@id`:** if the tweet is stored, render it with no Twitter call, plus a
  "Load replies" link that does the live conversation fetch. Otherwise behave as today (live, with
  crawlers blocked).
- **`/@name` (tweets tab):** for followed accounts, render the stored timeline and page through it
  with `stored:<time>:<id>` cursors. When the stored window ends, a "Load older (live)" link opens
  `/@name?live=1` (a full page, not infinite-scroll appended). Other accounts, other tabs, and
  Twitter cursors stay live. JSON for a stored tweet carries `"stored": true` and a `live_url`.

### 6.4 Past editions

`/editions` lists the editions in the 7-day window. `/editions/@id` renders that edition's overview.

### 6.5 JSON

With `Accept: application/json`:
- `/` returns `{edition: <overview>, tweets, pagination}`;
- `/editions/@id` returns the overview;
- list feeds return the existing timeline shape with a working `next_cursor`.

## 7. Edition pipeline

```mermaid
flowchart TD
  S[Scheduler: compute start time for next slot] --> L{Acquire Redis lock}
  L -->|held| X[Skip: another run active]
  L --> U[Collect users across all lists]
  U --> P{Probe mode}
  P -->|off| Q[Queue every user]
  P -->|shadow| Q2[Probe + queue every user; record predictions]
  P -->|filter| Q3[Probe; queue changed users + users not fetched in 24h]
  Q --> W
  Q2 --> W
  Q3 --> W
  W[Per-session workers: paced fetch + page back until caught up] --> H{Session healthy?}
  H -->|bench| R[Reassign its remaining users to healthy sessions]
  R --> W
  H --> C[Compute stats]
  C --> M[LLM: Talked about]
  M --> PUB[Publish edition: complete / partial]
```

### 7.1 Scheduler

- **Configured times:** `editionTimes = "08:30,12:00,18:00"`, `editionTimezone = "America/New_York"`.
- **Time zones:** Nim's `std/times` has no time-zone database. Set `TZ=America/New_York` in the
  container, add `tzdata` to the image, and use `local()`. Unit tests must cover both
  daylight-saving transitions.
- **Start time:** `start = target − estimatedDuration − 5 min buffer − random(0, 8) min`, where
  `estimatedDuration = max over sessions(expected requests) × mean gap`. The expected request count
  comes from the same slot's previous edition. Before any history exists, use the number of users.
  This adapts on its own to the rollout and to savings from the probe.
- **No catch-up after downtime:** startup never fetches. A missed slot is skipped, and the next
  edition covers the gap because each account is paged back to its last stored tweet (§7.3).
- **Lock:** `SETNX nitpick:edition:lock` plus a 3 h `EXPIRE`, so only one edition runs at a time.
  A lock found without a TTL (a crash between the two commands) gets one on the next attempt, so it
  can never block editions for more than 3 h. The Redis client has no `SET … NX EX`, and its
  pipelining leaves a connection unusable after a network error, so it isn't used.
- **Redis errors never crash the process:** a run that can't take the lock or throws is published
  as `failed` (in memory even if Redis can't save it).
- **Failures are published:** if a run throws, a `failed` edition record (with the error) is saved,
  so `/.health` turns red.
- **Manual run:** `POST /.editions/run`, only when `enableDebug` is on, gated by the config value
  `adminToken`, with a 60-minute cooldown. It exists for operations, not for readers.
- **Kill switch:** the whole scheduler runs only when `[Editions] enabled = true`. It defaults to
  `false` in `nitter.example.conf` and in every development config, so a local run can never fetch
  on its own.

### 7.2 Sessions

- **Assignment:** each user's primary session is `hash(username) mod N`, using the session `id`
  from `sessions.jsonl` (every session must have one; startup fails otherwise). When a session is
  benched, its users are spread over the healthy sessions by a second hash; other users stay put.
- **Pacing:** each session runs its own queue (shuffled per edition), one request at a time, with a
  random gap of 15–40 s between requests. During rollout, `paceMultiplier` scales the gap.
  Concurrency per session is 1.
- **Health per session:** a strike for each API or network failure. Redis and parsing errors mark
  the account missing without a strike. An empty timeline or an unresolvable account is not a
  strike on its own: it becomes one when 3 accounts in a row on the same session return nothing
  (those accounts are then missing). Otherwise such accounts are listed as "no tweets or not
  found", count toward a complete edition, and are rechecked after 24 h. After 3 consecutive
  strikes the session is **benched** for the rest of the edition and for the next one. A success
  clears the strikes. Strikes and benches are stored in `nitpick:session:<id>` and survive restarts.
- **Rate-limit headers:** when `x-rate-limit-remaining` is 10% of the limit or less, that session
  pauses until the reset time (this shouldn't happen at these volumes).
- **Rollout control:** `activeSessions` loads only the first N sessions of `sessions.jsonl` into
  the pool, for editions and for every live request alike (§11).

### 7.3 Fetching one account

1. Resolve the user ID (cached forever in the existing `pid:` hash).
2. Fetch the first page of the tweets timeline.
3. Store every tweet that isn't pinned (§7.5).
4. **Caught up?** If the page contains a non-pinned tweet with ID ≤ the account's high-water mark,
   stop. Otherwise, if there is a cursor and fewer than 3 pages have been fetched (D12), fetch the
   next page.
5. **Capped:** reaching the cap without catching up marks the account as **capped** in this
   edition, with an estimate of the missed count when the probe provides one.
6. **First run:** with no high-water mark yet, fetch 1 page only.
7. **High-water mark:** set it to the newest non-pinned tweet ID seen.

**With the probe:** pages to fetch = `min(⌈Δcount/20⌉, 3)`, and step 4 still applies.
`Δcount = 0` means skip the account. The count includes replies, which the timeline excludes, so a
nonzero change can produce an empty fetch; that is harmless. A negative change (deletions) still
triggers a fetch.

### 7.4 Probe (batch post counts)

- **Request:** one GraphQL request returns `statuses_count` (`User.tweets`) for many users. The
  candidate is Twitter's web query `UsersByRestIds`.
- **Not in `consts.nim` yet:** its query ID, feature flags and maximum batch size have to be taken
  from a current client before implementation. That task must not send authenticated requests from
  a development machine.
- **Budget:** one request per session per edition (about 47 users each). If the batch limit is
  lower, use ⌈users/limit⌉ requests.
- **Modes** (`probeMode = off | shadow | filter`):
  - `off`: fetch everyone.
  - `shadow`: probe, store the predictions, fetch everyone anyway, and record false negatives
    (accounts predicted unchanged whose fetch found new non-pinned tweets above the high-water mark).
  - `filter`: fetch only accounts with a changed count, **plus any account not fetched in the last
    24 h** (the safety net for a deletion and a new post cancelling out).
- **When to switch to filter:** after 7 days of shadow mode (21 editions) with zero false negatives
  and the probe present in every edition.
- **Activity stats:** in filter mode, `Δcount` also supports "@X posted N times" without a fetch.

### 7.5 Storage (Redis)

| Key | Type | Contents | TTL |
|---|---|---|---|
| `tl:<username>` | ZSET | member = tweet ID (string), score = `created_at` epoch seconds | 7 days, refreshed and trimmed on each write (unfollowed accounts expire) |
| `t:<id>` | string | tweet (existing format) | 7 days; existing "never shorten" guard kept |
| `nitpick:user:<username>` | hash | `hw` (high-water mark), `hwPrev` (mark before the latest edition), `fetchedAt`, `statusesCount`, `session`, `unavailableAt` | 30 days, refreshed on write |
| `nitpick:session:<id>` | hash | `strikes`, `benchedEditions`, `lastSuccessAt` | 30 days |
| `nitpick:edition:<id>` | string | compressed edition record (§7.6) | 8 days |
| `nitpick:editions` | ZSET | edition ID, scored by publish time | trimmed to 7 days |
| `nitpick:edition:lock` | string | lock | 3 h |

- **Scores are timestamps, not tweet IDs.** Tweet IDs (~2.1×10¹⁸) are larger than a double can
  represent exactly (2⁵³), so ID scores would mis-order tweets.
- **Ties:** compare by ID in Nim when tweets share a timestamp.
- **Building a list feed when read:** fetch the top N of each member's `tl:` set with
  `ZREVRANGEBYSCORE … LIMIT`, then merge, deduplicate and page in Nim. The cursor is
  `<epochSeconds>:<tweetId>`. No feed is stored or cached.
- **Removed:**
  - keys: `nitpick:feed:list:*`, `nitpick:feed:global`;
  - the `GlobalFeed` and `SearchPoolEntry` types;
  - code: `getListFeed`, `updateListFeed`, `clearListFeed`, `fetchFeed`, `fetchGlobalFeed`,
    `startFeedRefresher`;
  - config: `feedRefreshMinutes`, `staggeredRefresh`;
  - the debug endpoints `/.feed` and `/.feed/clear`.

  Leftover keys are deleted once, at deploy.

### 7.6 Edition record

```
id, slot (morning|midday|evening), target, startedAt, publishedAt,
windowStart (= previous edition's publishedAt, or target − 24h), status (complete|partial|failed),
counts: {tweets, accounts, requests, perSession},
missing: [username], capped: [{username, estMissed}],
probe: {mode, predictedChanged, falseNegatives},
lists: [{name, newCount, activeAccounts, topTweetIds[3]}],
busiest: [{username, count}],
topics: [{title, summary, tweetIds, continuing}] | null, topicsError?
```

**Edition status:**
- `partial`: one or more accounts are missing (fetch failed, or the session was benched with no
  healthy fallback).
- `failed`: no account was fetched.

### 7.7 Overview stats (no LLM)

- **Per list:** new tweets (created after `windowStart`) and the number of active accounts.
- **Top tweets per list:** the top 3 by relative engagement.
  - `engagement = likes + 2·retweets + replies`
  - `relative = engagement / max(1, median engagement of that account's tweets in the 7-day window)`
  - Use raw engagement when an account has fewer than 5 stored tweets.
- **Busiest accounts:** the top 5 by new-tweet count.
- **Health line:** fetched / total, capped, missing, session states.

## 8. Capacity and pacing

These are estimates. Assumptions: about 142 accounts, of which about 25 are news/aggregator
accounts that post heavily all day; other accounts post a few times a day, rarely in the evening;
20 tweets per page.

| Edition | Without probe (off/shadow) | With probe (filter) | Requests per session (3), filter |
|---|---|---|---|
| Morning (14.5 h gap) | about 142 + 40 extra pages ≈ 180 | ≈ 3 + 25×2 + about 30 others ≈ 85 | about 28 |
| Midday (3.5 h) | about 142 + 10 ≈ 150 | ≈ 3 + 25 + about 25 ≈ 55 | about 18 |
| Evening (6 h) | about 142 + 20 ≈ 160 | ≈ 3 + 25×1.5 + about 35 ≈ 75 | about 25 |
| **Per day** | **≈ 490** | **≈ 215** | **≈ 70** |

**Comparison:** today it is about 13,600 a day, which is 28× more than without the probe and 60×
more than with it.

**Pacing:** with a mean gap of 27.5 s, 3 sessions and no probe, the morning edition takes about
28 min. In filter mode it takes about 13 min.

**Rate limits:** the measured timeline limit is about 500 requests per 15 min per session, so it is
never close to binding. Pacing exists for how the traffic looks to X, not for quota.

## 9. LLM: "Talked about"

- **Provider:** OpenCode Go; model DeepSeek V4.1 Flash.
- **Config section `[LLM]`:** `enabled`, `baseUrl`, `model`, `maxInputTokens` (default 40000),
  `timeoutSeconds` (60), `includePreviousSummary` (true).
- **API key:** the environment variable `NITPICK_LLM_API_KEY`, never in `nitter.conf`.
- **To confirm at implementation:** the base URL and request format (assumed OpenAI-compatible chat
  completions).
- **Calls:** one per edition, after the stats are computed.
- **Input, compact and line-oriented:**
  `id | @author | lists | HH:MM | likes/RTs/views | text (≤400 chars) | quoted: text (≤200 chars)`.
  - Retweets of the same original are merged into one line that lists who retweeted.
  - If over `maxInputTokens`, keep the highest-ranked tweets by relative engagement and state the
    number dropped.
- **Context from the previous edition:** when `includePreviousSummary` is on, the previous edition's
  topic titles and summaries (about 300 tokens) are included. The model marks topics `continuing`
  and covers them only if there is something new. Raw history is never sent, because it adds cost
  and anchors the model on old news. The flag exists so we can compare quality with and without it.
- **Output:** JSON only, `{topics: [{title, summary (≤2 sentences), tweet_ids, continuing}]}`, at
  most 8 topics.
- **Validation:**
  - drop tweet IDs that weren't in the input;
  - drop topics left with fewer than 2 distinct authors;
  - parse failure → retry once, then publish the edition with `topics = null` and `topicsError`.
- **Rendering:** title, summary, and chips linking to the cited tweets' local `/status` pages.
- **Cost:** about 3 calls a day, each with about 15–40k input and 1k output tokens.

## 10. Health and alerts

`/.health` returns:
- **`sessions`:** per session — `id`, `state` (active/benched/invalid), `strikes`, `lastSuccessAt`,
  `requestsToday`;
- **`edition`:** last ID, status, `publishedAt`, `nextTarget`;
- **`probe`:** mode, false negatives over the last 7 days.

It returns **503** when:
- the last edition `failed`;
- a scheduled slot passed more than 60 min ago without an edition for it (skipped, lock held,
  crashed, or still running), counting slots since the process started;
- all active sessions are benched.

A `partial` edition still returns 200, but the overview shows it.

**Monitoring:** uptime-kuma gets an HTTP monitor on `http://nitpick:8080/.health` (container
network) that alerts on any non-200. The compose healthcheck (wget, from PR #4) stays as it is.

## 11. Rollout

**Before the first deploy:**
- prod `sessions.jsonl` holds the 3 new sessions only;
- the local `sessions.jsonl` is deleted;
- `enableRSS = false`, `TZ` and `tzdata` are in place;
- `[Editions] enabled = true` in prod only.

| Step | Config | Gate before the next step |
|---|---|---|
| 1 | `activeSessions = 1`, `paceMultiplier = 1.5`, `probeMode = off` | 3 complete editions, session healthy |
| 2 | `activeSessions = 2`, `paceMultiplier = 1.25` | 3 complete editions |
| 3 | `activeSessions = 3`, `paceMultiplier = 1.0` | 3 complete editions |
| 4 | `probeMode = shadow` | 21 editions, zero false negatives |
| 5 | `probeMode = filter` | — |

- **Step 1 duration:** about 142 requests × 41 s ≈ 100 min. The scheduler's start-time estimate
  absorbs this automatically.
- **If a session is benched during rollout:** stop advancing. Check that account in a browser before
  continuing.

## 12. Implementation phases

| Phase | Scope | Ships to prod? |
|---|---|---|
| A | Per-user storage, list feeds built when read with cursor paging, stored tweet/profile pages (D2), removal of the old feed code | Together with B (no separate refresher to feed it) |
| B | Scheduler, edition record, paced per-session workers, paging back until caught up, per-session health, `/.health`, `[Editions]` config | Yes (rollout steps 1–3) |
| C | Overview stats, home page overview with dismissal, `/editions` pages, JSON | Yes |
| D | LLM "Talked about" | Yes, once the API key is provided |
| E | Probe: query ID, shadow mode, filter mode | Yes (rollout steps 4–5) |

## 13. Testing

- **No test or verification may send live Twitter requests.** Use fixtures recorded from existing
  parser test data, and run the scheduler with `[Editions] enabled = false`.
- **Nim unit tests:**
  - slot and start-time calculation, including both DST transition days;
  - session assignment and fallback when a session is benched;
  - paging back until caught up (overlap, pinned tweet ignored, page cap, first run);
  - feed merging when read (ties, cursors, membership changes);
  - relative engagement;
  - LLM output validation (unknown IDs, single-author topics, malformed JSON);
  - probe delta → page count.
- **Redis tests** use a throwaway local key prefix.
- **Existing Python UI tests:** update the feed tests that depend on `/.feed` and `/.feed/clear`.
  Add an overview test (collapse persists, reopens when the edition ID changes).

## 14. Risks

| Risk | Mitigation |
|---|---|
| Sessions linked by the shared server IP, so one flag hits all three | Health per session; bench on the first signs; rollout gates. A second IP for one session can be added later if needed |
| Recognisable daily pattern | Random start offset, shuffled queues, random gaps |
| Probe query unavailable or changed | `probeMode = off` is a full, working fallback |
| An aggregator posts more than 60 tweets per edition | Flagged as capped in the overview; raise D12 if this happens often |
| LLM outage or bad output | Edition publishes without topics; validation drops made-up IDs |
| OpenCode Go says it is meant for coding-agent traffic and monitors for abuse | 3 small calls a day, identified with its own user agent and `x-opencode-session`; switch `baseUrl`/`model` to a pay-as-you-go provider if it becomes a problem |
| An edition overruns its target | Published late; the overview shows the real publish time; the next start estimate learns from it |

## 15. Open items

- **API key:** set `NITPICK_LLM_API_KEY` on the server, then `[LLM] enabled = true`. Base URL
  `https://opencode.ai/inference/go/openai/v1` is taken from OpenCode's docs; untested with a real key.
- **Probe:** query ID `ubfbnAM4qTlMTOYleYhXSg/UsersByRestIds` and its feature flags come from
  public client code (twscrape, fa0311/TwitterInternalAPIDocument), not from a request of ours. Batches
  are 50 IDs; the real limit and response shape are confirmed only by shadow mode (§11 step 4).
- **uptime-kuma** monitor setup on the server (§10).
