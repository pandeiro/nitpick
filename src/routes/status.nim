# SPDX-License-Identifier: AGPL-3.0-only
import asyncdispatch, strutils, sequtils, uri, options, sugar, json

import jester, karax/[karaxdsl, vdom]

import router_utils
import ".."/[types, formatters, api, redis_cache, json_api, bots]
import ../views/[general, status]

export uri, sequtils, options, sugar
export router_utils
export api, formatters, redis_cache
export status

proc setConversationPinStatus*(conv: Conversation) {.async.} =
  if conv.tweet != nil:
    conv.tweet.pinned = await isPinned(conv.tweet.id)
  for chain in [conv.before, conv.after]:
    for tweet in chain.content:
      if tweet != nil:
        tweet.pinned = await isPinned(tweet.id)
  for chain in conv.replies.content:
    for tweet in chain.content:
      if tweet != nil:
        tweet.pinned = await isPinned(tweet.id)

proc createStatusRouter*(cfg: Config) =
  router status:
    get "/@name/status/@id/?":
      cond '.' notin @"name"
      blockCrawlers(cfg)
      let id = @"id"

      if id.len > 19 or id.any(c => not c.isDigit):
        resp Http404, showError("Invalid tweet ID", cfg)

      let prefs = requestPrefs()

      # used for the infinite scroll feature
      if @"scroll".len > 0:
        let replies = await getReplies(id, getCursor())
        if replies.content.len == 0:
          resp Http404, ""
        resp $renderReplies(replies, prefs, getPath())

      let
        cursor = getCursor()
        numericId = try: parseBiggestInt(id).int64
                    except ValueError: 0'i64
      if numericId <= 0:
        resp Http404, showError("Invalid tweet ID", cfg)
      var stored: Tweet
      if cursor.len == 0 and @"live".len == 0:
        stored = await getCachedTweet(numericId, fetch=false)
      let fromStore = not stored.isNil and stored.id != 0
      var conv: Conversation
      if fromStore:
        conv = Conversation(tweet: stored, replies: Result[Chain](beginning: true))
      else:
        conv = await getTweet(id, cursor)

      if conv == nil or conv.tweet == nil or conv.tweet.id == 0:
        var error = "Tweet not found"
        if conv != nil and conv.tweet != nil and conv.tweet.tombstone.len > 0:
          error = conv.tweet.tombstone
        
        let acceptJson = acceptJson()
        if acceptJson:
          respJson(errorJson("NOT_FOUND", error), Http404)
        resp Http404, showError(error, cfg)

      await setConversationPinStatus(conv)

      let acceptJson = acceptJson()

      if acceptJson:
        var js = toJson(conv)
        if fromStore:
          js["stored"] = %true
          js["live_url"] = %("/" & @"name" & "/status/" & id & "?live=1")
        respJson(js)
      else:
        let
          title = pageTitle(conv.tweet)
          ogTitle = pageTitle(conv.tweet.user)
          desc = conv.tweet.text

        var
          images = conv.tweet.photos.mapIt(it.url)
          video = ""

        if conv.tweet.video.isSome():
          images = @[get(conv.tweet.video).thumb]
          video = getVideoEmbed(cfg, conv.tweet.id)
        elif conv.tweet.gif.isSome():
          images = @[get(conv.tweet.gif).thumb]
          video = getPicUrl(get(conv.tweet.gif).url)
        elif conv.tweet.card.isSome():
          let card = conv.tweet.card.get()
          if card.image.len > 0:
            images = @[card.image]
          elif card.video.isSome():
            images = @[card.video.get().thumb]

        let html = renderConversation(conv, prefs, getPath() & "#m")
        if fromStore:
          let liveLink = "/" & @"name" & "/status/" & id & "?live=1"
          let more = buildHtml(nav(class="timeline-live-more")):
            a(href=liveLink):
              text "Load replies"
          html.add more
        resp renderMain(html, request, cfg, prefs, title, desc, ogTitle,
                        images=images, video=video)

    get "/@name/status/@id/history/?":
      cond '.' notin @"name"
      blockCrawlers(cfg)
      let id = @"id"

      if id.len > 19 or id.any(c => not c.isDigit):
        resp Http404, showError("Invalid tweet ID", cfg)

      let edits = await getGraphEditHistory(id)
      if edits.latest == nil or edits.latest.id == 0:
        resp Http404, showError("Tweet history not found", cfg)

      let
        prefs = requestPrefs()
        title = "History for " & pageTitle(edits.latest)
        ogTitle = "Edit History for " & pageTitle(edits.latest.user)
        desc = edits.latest.text

      let html = renderEditHistory(edits, prefs, getPath())
      resp renderMain(html, request, cfg, prefs, title, desc, ogTitle)

    get "/@name/@s/@id/@m/?@i?":
      cond @"s" in ["status", "statuses"]
      cond @"m" in ["video", "photo"]
      redirect("/$1/status/$2" % [@"name", @"id"])

    get "/@name/statuses/@id/?":
      redirect("/$1/status/$2" % [@"name", @"id"])

    get "/i/web/status/@id":
      redirect("/i/status/" & @"id")

    get "/@name/thread/@id/?":
      redirect("/$1/status/$2" % [@"name", @"id"])
