# SPDX-License-Identifier: AGPL-3.0-only
import asyncdispatch, json, options
import jester, karax/[karaxdsl, vdom]
import router_utils
import ".."/[types, editions]
import ../views/[general, editions]

proc createEditionsRouter*(cfg: Config) =
  router editions:
    get "/editions/?":
      let all = await listEditions()
      if acceptJson():
        respJson %all
      resp renderMain(renderEditionsList(all), request, cfg, requestPrefs(), "Editions")

    get "/editions/@id/?":
      let edition = await getEdition(@"id")
      if edition.isNone:
        if acceptJson():
          respJson(%*{"error": {"code": "NOT_FOUND", "message": "Edition not found"}}, Http404)
        resp Http404, showError("Edition not found", cfg)
      let e = edition.get
      if acceptJson():
        respJson %e
      let
        tweets = await editionTweets(e)
        html = buildHtml(tdiv(class="timeline-container")):
          renderOverview(e, tweets, 0, collapsible=false)
      resp renderMain(html, request, cfg, requestPrefs(), editionTitle(e.slot))

    post "/.editions/run":
      cond cfg.enableDebug
      if cfg.editionAdminToken.len == 0 or @"token" != cfg.editionAdminToken:
        resp Http403, "Forbidden"
      let err = triggerManualRun()
      if err.len > 0:
        resp Http409, err
      resp Http202, "Edition started"
