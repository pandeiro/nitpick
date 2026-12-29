# Changelog

## [2026-12-28] — Fix "Load more" on list feeds and misread timeline fields

### Problem

`views/timeline.nim` and `views/search.nim` were compiled with a different
memory layout for `Option[Tweet]` than the rest of the app. Arguments passed
after `pinned` to `renderTimelineTweets` were read from the wrong place:
`listName` arrived empty, so "Load more" on a list feed linked back to the
default feed. Tweet fields after `retweet` (such as `pinned`, `replyId`,
`threadId`) were read at the wrong offsets in those two views.

### Change

- Declare the `pinned` parameter as `Option[Tweet]` explicitly, so every
  module uses the same layout.
- CI compiles to C and fails if any struct is laid out differently in two
  modules (`tools/check_c_layouts.py`).

## [2026-12-27] — Nitpick Editions: three scheduled fetches a day instead of polling

### Problem

The 15-minute refresher sent about 13,600 timeline requests a day from one
session, in bursts, and stored each list's feed as an expiring list of IDs.
When that session was restricted, every feed went blank, list membership
changes waited for the next fetch, and feeds stopped paging after 50 tweets.

### Change

- **Editions** (`src/editions.nim`): editions are ready by 8:30 AM, 12:00 PM
  and 6:00 PM New York time. Each run starts early enough to finish in time,
  with a random offset. Every session fetches its own share of accounts, one
  request every 15–40 s. Accounts are paged back to the last stored tweet,
  at most 3 pages. A session with 3 failures in a row is benched and its
  accounts move to the others. Nothing is fetched at startup, and the
  scheduler only runs with `[Editions] enabled = true`.
- **Storage:** each account's tweets are kept in `tl:<user>` for 7 days. List
  feeds are merged from their members when read, with real pagination, so
  membership changes apply immediately.
- **Home overview:** edition header, per-list counts and top tweets, busiest
  accounts, fetch health, and an LLM "Talked about" section. The overview
  collapses per browser until the next edition. Past editions are at
  `/editions`.
- **Fewer live calls:** tweet and profile pages use stored data when they
  have it ("Load replies" / "Load more" fetch live). RSS is off in the
  example config.
- **Probe:** optional batch post-count check (`probeMode = shadow | filter`)
  to skip accounts that haven't posted.
- **`/.health`:** reports each session and the last edition. It returns 503
  when the last edition failed, an edition is more than an hour overdue, or
  every session is benched.
- **Removed:** the 15-minute refresher, `nitpick:feed:*` keys,
  `feedRefreshMinutes`, `/.feed` and `/.feed/clear`.

## [2026-12-26] — Detect a restricted session instead of silently blanking feeds

### Problem

At 17:13 UTC the only account session stopped returning timeline data. That
followed a burst of requests that ran the same `sessions.jsonl` from a second
IP (a local dev instance whose refresher fired on startup). Every fetch came
back as a successful, empty timeline: nothing was logged, `/.health` stayed
green, and the refresher kept sending ~570 requests/hour on the flagged
account. All `nitpick:feed:*` keys expired an hour later and every feed went
blank.

### Fix

- `fetch` now reads the response's `errors` array. The old check called
  `getError` on the response object, which only handles arrays, so it never
  fired. Unknown or unhandled codes are logged. When the response carries no
  data, token/lock errors invalidate the session and rate-limit errors mark
  it limited.
- The refresher counts chunks that yield no tweets (empty, failed, or
  skipped fetches, or an iteration that threw). It logs a warning and backs
  off exponentially up to 8× the interval. An iteration error no longer
  kills the loop, and a chunk index past the end no longer crashes small
  follow sets. `/.health` gains a `feed_refresher` block and returns 503
  after 3 empty chunks in a row or when the loop stalls.
- The refresher waits one interval before its first chunk, so restarts and
  local runs don't send a burst of requests.
- Feed keys and the tweets the refresher ingests now live 24 hours instead
  of 1, so an outage shows a stale feed rather than an empty one. Caching a
  tweet never shortens a longer TTL it already has.
- The container healthcheck uses `wget` (the image has no `curl`), so
  "unhealthy" now means something.

## [2026-09-12] — Block AI crawlers before they cost Twitter API calls

### Problem

Single-session pool (`/.health` showed 1 session) means any crawler surge
across profile/status/search/RSS pages can exhaust the 15-minute Twitter
rate-limit window, starving the feed refresher until the feed cache expires
entirely (observed: zero `nitpick:feed:*` keys in Redis). The Meta-crawler
nginx `444` block was the precedent; AI crawlers (GPTBot, ClaudeBot, Qwen,
Kimi, CCBot, Amazonbot, … — ~1.6k hits/day each) had no equivalent guard,
and `robots.txt` alone doesn't stop non-compliant bots.

### Fix

- New `src/bots.nim`: `isCrawlerBot()` UA matcher (specific tokens only —
  never generic "bot", so Twitterbot link previews and uptime monitors keep
  working) plus `blockCrawlers` / `blockCrawlersJson` route templates that
  403 before any Twitter API call is made.
- Wired into all API-costly routes: profile (`/@name`), status + history,
  search, lists, all RSS feeds, and the JSON profile branch in `nitter.nim`.
- Explicit AI-crawler stanzas in `public/robots.txt` for compliant bots.
- `tests/test_bots.nim` covers crawler + human + monitor UAs.

 Vuln scanners (GCP IPs probing wp-config/actuator paths) were verified to
 only hit dead backends (502s) and never reach the app — junk paths 404
 before any API call, so no guard needed there.

## [2026-06-13] — Single-session feed refresher resilience

### Problem

Production deployment at `https://twitter.ottertime.com` appeared to stop updating. The home feed showed tweets that were 2–3 hours old, and the `lastUpdated` timestamp in the feed cache was stale.

### Investigation

1. **Confirmed deployment was current**: Container was 2 hours old, running the latest `main` commit (`ea1f4a7`). GitHub Actions showed build and deploy completed successfully at `05:04 UTC`.

2. **Checked Redis cache state**: The `nitpick:feed:global` key existed with TTL ~3500s, but `nitpick:feed:global:tweetIds` (a separate list key) had length 0. The feed was stored as a compressed `GlobalFeed` blob, but the per-list tweet ID lists were empty. This was a red herring — the actual tweet IDs were inside the blob.

3. **Inspected session pool health**: `/.health` endpoint revealed only **1 session** in the pool (`_pandeiro`). The `limited` count was 0, but the `requests` counter showed 251 requests on `UserWithProfileTweetsQueryV2` over 2 hours.

4. **Read Docker logs**: The logs were filled with two repeating patterns:
   - `[sessions] no sessions available for API: ...UserWithProfileTweetsQueryV2`
   - `[feed-refresher] Fetch failed for '<user>' (1/3): no sessions available`
   - `[feed-refresher] Skipping '<user>' for ~10 cycles (3 failures)`

5. **Identified the root cause**: The `getSession` proc in `src/auth.nim` does **not queue**. When a batch of 5 futures tries to acquire a session, the first 3 succeed (`pending` becomes 0→1→2→3, and `maxConcurrentReqs = 2` means `pending > 2` is the cutoff). The 4th and 5th futures see `pending = 3 > 2` and immediately raise `NoSessionsError`. The `skipCounters` in `src/feed.nim` then marks these users as "failed." After 3 consecutive cycles, they are skipped for 10 cycles. The skip counters were **misdiagnosing a concurrency bottleneck as a user failure**.

6. **Verified rate limit was not exhausted**: Only 251 requests on `UserWithProfileTweetsQueryV2` over 2 hours. The endpoint limit is ~500 per 15-minute window. The problem was not rate limits — it was the batch size (5) exceeding the single session's concurrency capacity (3).

### Root cause

- **RFC assumption violated**: The RFC assumed 4+ sessions in the pool. With 1 session, batch size 5 creates a 40% failure rate.
- **No queueing**: `getSession` raises immediately instead of waiting for the session to become available.
- **15-minute interval too conservative**: With 1 session, a full cycle takes ~1–2 minutes. Waiting 15 minutes between cycles leaves the feed stale for no reason.

### Fix

| File | Change | Rationale |
|---|---|---|
| `src/feed.nim` | `refreshBatchSize` 5 → 3 | Matches single-session concurrency capacity (`maxConcurrentReqs = 2` allows 3 concurrent requests) |
| `src/auth.nim` | `getSession` now retries with `500ms` sleep up to `60s` timeout | Requests serialize into a queue instead of failing with `NoSessionsError` |
| `src/config.nim` | `feedRefreshMinutes` default 15 → 5 | 318 requests per 15-minute window is 64% of the 500 limit, leaving 36% headroom for user-facing traffic |
| `nitter.example.conf` | Documented `feedRefreshMinutes = 5` | Makes the default visible in the example config |

### Verification

- `nim check src/nitter.nim` ✅ SuccessX
- `nimble build -d:release` ✅ Binary built successfully
