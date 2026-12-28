# SPDX-License-Identifier: AGPL-3.0-only
import json
import jester
import router_utils
import ".."/[auth, types, redis_cache, editions]

proc healthJson*(): JsonNode =
  result = getSessionPoolHealth()
  result["editions"] = editionsHealthJson()

proc createDebugRouter*(cfg: Config) =
  router debug:
    get "/.health":
      respJson(healthJson(), if editionsHealthy(): Http200 else: Http503)

    get "/.sessions":
      cond cfg.enableDebug
      respJson getSessionPoolDebug()

    get "/.following/clear":
      cond cfg.enableDebug
      await clearFollowingList()
      resp "Following cleared"
