# SPDX-License-Identifier: AGPL-3.0-only
import json
import jester
import router_utils
import ".."/[auth, types, redis_cache, feed]

proc healthJson*(): JsonNode =
  result = getSessionPoolHealth()
  result["feed_refresher"] = getRefresherHealth()

proc createDebugRouter*(cfg: Config) =
  router debug:
    get "/.health":
      respJson(healthJson(), if refresherHealthy(): Http200 else: Http503)

    get "/.sessions":
      cond cfg.enableDebug
      respJson getSessionPoolDebug()

    get "/.feed":
      cond cfg.enableDebug
      respJson await getGlobalFeedDebug()

    get "/.feed/clear":
      cond cfg.enableDebug
      await clearGlobalFeed()
      resp "Feed cleared"

    get "/.following/clear":
      cond cfg.enableDebug
      await clearFollowingList()
      resp "Following cleared"
