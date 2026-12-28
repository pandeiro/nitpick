# Agent Guidelines

## Environment Setup

If `mise.toml` is present in the project root, the project uses mise for tool version management.

Before running Nim commands (`nim`, `nimble`), ensure the mise environment is activated:

```bash
source ~/.bashrc 2>/dev/null || true
/root/.local/bin/mise install  # Install tools from mise.toml
/root/.local/bin/mise exec -- nim check src/nitter.nim
```

Or use the full path to mise binaries:
```bash
/root/.local/bin/mise exec -- nimble build
```

## Build Commands

- **Typecheck**: `nim check src/nitter.nim`
- **Build**: `nimble build`
- **Install deps**: `nimble install -y`

## Tests

- **Editions unit tests**: `mise exec -- nim r --mm:refc --nimcache:/tmp/nc_refc tests/test_editions.nim` (sets its own `TZ`)
- **C layout check**: `mise exec -- nim c --compileOnly -d:danger --mm:refc --nimcache:/tmp/nc src/nitter.nim && python3 tools/check_c_layouts.py /tmp/nc`. Nim can emit two layouts for `Option[Tweet]` (it is instantiated inside `Tweet`'s own recursive definition); a proc whose parameter type is inferred from `none(Tweet)` gets the other one and misreads every argument after it. Always write `pinned: Option[Tweet] = none(Tweet)`, never `pinned=none(Tweet)`.
- Never point a local instance at real sessions. For end-to-end checks use fake sessions and `apiProxy` pointing at a local fake API.

## Typecheck After Changes

Always run `nim check src/nitter.nim` after modifying any `.nim` files to catch type errors, missing imports, and syntax issues before committing.

## Code Style

- Do not add comments unless explicitly requested
- Follow existing patterns and conventions in the codebase

## Git Workflow

- Stage and commit changes at your discretion
- Never push to remote without first asking the user, unless the user explicitly directs you to push

## Architecture

### Editions

Nitpick fetches followed accounts three times a day ("editions") instead of polling. Spec: `doc/EDITIONS_SPEC.md`.

- `src/editions.nim`: scheduler, paced per-session workers, edition records, overview stats, `/.health` data, list feeds built at read time, stored profiles
- `src/editions_core.nim`: pure helpers (schedule, session assignment, paging, cursors, stats, `Edition` types); unit-tested
- `src/llm.nim`: "Talked about" topics (OpenAI-compatible chat completions; key in `NITPICK_LLM_API_KEY`)
- The scheduler only runs with `[Editions] enabled = true`; never enable it outside production
- Each session fetches its own users (stable hash), one request at a time with a 15–40 s random gap; 3 consecutive failures bench a session for that edition and the next
- Accounts are paged back to their stored high-water mark, at most `maxPages` pages

**Redis keys:**
- `tl:<user>` – sorted set of tweet IDs scored by creation time (seconds), trimmed to `retentionDays`
- `t:<id>` – tweet bodies, TTL = retention
- `nitpick:user:<user>` – hash: `hw`, `fetchedAt`, `statusesCount`, `session`
- `nitpick:edition:<id>`, `nitpick:editions` (sorted by publish time), `nitpick:edition:lock`
- `nitpick:session:<id>` – persisted strikes/benches per session
- `[Editions] activeSessions` limits the whole session pool, not just edition workers

### Following Lists

Users can be organized into multiple following lists. Each list has its own chronological feed.

**Redis Keys:**
- `following:global` - Default list (backward compatible with original single-list)
- `following:lists` - Set of custom list names
- `following:list:<name>` - Set of usernames for each custom list

**Key Functions (`src/redis_cache.nim`):**
- `getListNames()` - Returns all list names (always includes "default")
- `getListMembers(name)` - Get usernames in a specific list
- `getUserLists(username)` - Get all lists a user belongs to
- `addToList(name, username)` / `removeFromList(name, username)` - Modify list membership
- `createList(name)` / `deleteList(name)` - Manage lists

**Routes (`src/routes/follow.nim`):**
- `GET /following` - Shows all lists with members
- `POST /follow` / `POST /unfollow` - Accept `list` parameter
- `POST /lists/create` / `/lists/delete` - CRUD for lists

**Feed Filtering:**
- Home route `/?list=<name>` loads feed for that list
- `getListTimeline()` in `src/editions.nim` merges the members' `tl:` sets at read time, so membership changes apply immediately
