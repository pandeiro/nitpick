# SPDX-License-Identifier: AGPL-3.0-only
import asyncdispatch, strutils, sequtils, uri, options, times
import jester, karax/vdom

import router_utils
import ".."/[types, redis_cache, formatters, query, api, bots, editions]
import ../views/[general, profile, timeline, status, search]

export vdom
export uri, sequtils
export router_utils
export redis_cache, formatters, query, api, editions
export profile, timeline, status

proc getQuery*(request: Request; tab, name: string): Query =
  case tab
  of "with_replies": getReplyQuery(name)
  of "media": getMediaQuery(name)
  of "search": initQuery(params(request), name=name)
  else: Query(fromUser: @[name])

template skipIf[T](cond: bool; default; body: Future[T]): Future[T] =
  if cond:
    let fut = newFuture[T]()
    fut.complete(default)
    fut
  else:
    body

proc fetchProfile*(after: string; query: Query; skipRail=false): Future[Profile] {.async.} =
  let
    name = query.fromUser[0]
    userId = await getUserId(name)

  if userId.len == 0:
    return Profile(user: User(username: name))
  elif userId == "suspended":
    return Profile(user: User(username: name, suspended: true))

  var after = after
  if query.kind in {posts, replies} and after.startsWith("scroll"):
    after.setLen 0

  let
    rail =
      skipIf(skipRail or query.kind == media, @[]):
        getCachedPhotoRail(userId)

    user = getCachedUser(name)

  result =
    case query.kind
    of posts: await getGraphUserTweets(userId, TimelineKind.tweets, after, name)
    of replies: await getGraphUserTweets(userId, TimelineKind.replies, after, name)
    of media: await getGraphUserTweets(userId, TimelineKind.media, after, name)
    else: Profile(tweets: await getGraphTweetSearch(query, after))

  result.user = await user
  result.photoRail = await rail

  result.tweets.query = query
  
  if result.pinned.isSome:
    await cache(result.pinned.get)
  await cacheThreads(result.tweets.content)
  
  await setPinnedStatus(result.tweets.content)

proc useStored*(request: Request; query: Query; after: string): bool =
  query.kind == posts and query.fromUser.len == 1 and
    request.params.getOrDefault("live").len == 0 and
    (after.len == 0 or after.startsWith(storedCursorPrefix))

proc liveHref*(query: Query): string =
  "/" & query.fromUser[0] & "?live=1"

proc showTimeline*(request: Request; query: Query; cfg: Config; prefs: Prefs;
                   rss, after: string): Future[string] {.async.} =
  if query.fromUser.len != 1:
    let
      timeline = await getGraphTweetSearch(query, after)
    await setPinnedStatus(timeline.content)
    let html = renderTweetSearch(timeline, prefs, getPath())
    let lists = await getListNames()
    return renderMain(html, request, cfg, prefs, "Multi", rss=rss, lists = lists)

  let fromStore = useStored(request, query, after)
  var stored = none(Profile)
  if fromStore:
    stored = await getStoredProfile(query.fromUser[0], after)
  if fromStore and after.len > 0 and stored.isNone:
    return
  var profile: Profile
  if stored.isSome:
    profile = stored.get
  else:
    profile = await fetchProfile(after, query)
  template u: untyped = profile.user

  if u.suspended:
    return showError(getSuspended(u.username), cfg)

  if profile.user.id.len == 0: return

  let
    userLists = await getUserLists(u.username)
    allLists = await getListNames()
    pHtml = renderProfile(profile, prefs, getPath(), userLists, allLists)
  if stored.isSome and profile.tweets.bottom.len == 0:
    pHtml.add renderLiveMore(liveHref(query))
  result = renderMain(pHtml, request, cfg, prefs, pageTitle(u), pageDesc(u),
                      rss=rss, images = @[u.getUserPic("_400x400")],
                      banner=u.banner, lists = allLists)

template respTimeline*(timeline: typed) =
  let t = timeline
  if t.len == 0:
    resp Http404, showError("User \"" & @"name" & "\" not found", cfg)
  resp t

template respUserId*() =
  cond @"user_id".len > 0
  let username = await getCachedUsername(@"user_id")
  if username.len > 0:
    redirect("/" & username)
  else:
    resp Http404, showError("User not found", cfg)

proc createTimelineRouter*(cfg: Config) =
  router timeline:
    get "/i/user/@user_id":
      respUserId()

    get "/intent/user":
      respUserId()

    get "/intent/follow/?":
      let username = request.params.getOrDefault("screen_name")
      if username.len == 0:
        resp Http400, showError("Missing screen_name parameter", cfg)
      redirect("/" & username)

    get "/@name/?@tab?/?":
      cond request.reqMethod == HttpGet
      cond '.' notin @"name"
      cond @"name" notin ["pic", "gif", "video", "search", "settings", "login", "intent", "i", "following", "pinned", "pin", "unpin", "stats", "editions"]
      cond @"name".allCharsInSet({'a'..'z', 'A'..'Z', '0'..'9', '_', ','})
      cond @"tab" in ["with_replies", "media", "search", ""]
      blockCrawlers(cfg)
      let
        prefs = requestPrefs()
        after = getCursor()
        names = getNames(@"name")

      var query = request.getQuery(@"tab", @"name")

      if names.len != 1:
        query.fromUser = names

      if @"scroll".len > 0:
        if query.fromUser.len != 1:
          var timeline = await getGraphTweetSearch(query, after)
          if timeline.content.len == 0: resp Http404
          await setPinnedStatus(timeline.content)
          timeline.beginning = true
          resp $renderTweetSearch(timeline, prefs, getPath())
        elif useStored(request, query, after):
          let stored = await getStoredProfile(query.fromUser[0], after)
          if stored.isNone or stored.get.tweets.content.len == 0: resp Http404
          var tweets = stored.get.tweets
          tweets.beginning = true
          var html = $renderTimelineTweets(tweets, prefs, getPath())
          if tweets.bottom.len == 0:
            html &= $renderLiveMore(liveHref(query))
          resp html
        else:
          var profile = await fetchProfile(after, query, skipRail=true)
          if profile.tweets.content.len == 0: resp Http404
          profile.tweets.beginning = true
          resp $renderTimelineTweets(profile.tweets, prefs, getPath())

      let rssEnabled =
        if @"tab".len == 0: cfg.enableRSSUserTweets
        elif @"tab" == "with_replies": cfg.enableRSSUserReplies
        elif @"tab" == "media": cfg.enableRSSUserMedia
        elif @"tab" == "search": cfg.enableRSSSearch
        else: false

      let rss =
        if not rssEnabled: 
          ""
        elif @"tab".len == 0:
          "/$1/rss" % @"name"
        elif @"tab" == "search":
          "/$1/search/rss?$2" % [@"name", genQueryUrl(query)]
        else:
          "/$1/$2/rss" % [@"name", @"tab"]

      respTimeline(await showTimeline(request, query, cfg, prefs, rss, after))
