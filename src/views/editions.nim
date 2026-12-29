# SPDX-License-Identifier: AGPL-3.0-only
import std/[times, tables, strutils, uri]
import karax/[karaxdsl, vdom]
import ".."/[types, editions_core]

const dismissScript = """(function(){var d=document.querySelector('details.edition-overview[data-collapsible]');if(!d)return;var k='nitpick.overview.dismissed';if(localStorage.getItem(k)===d.dataset.edition)d.open=false;d.addEventListener('toggle',function(){if(d.open)localStorage.removeItem(k);else localStorage.setItem(k,d.dataset.edition);});})();"""

proc clock(t: int64): string =
  fromUnix(t).local.format("h:mm tt")

proc day(t: int64): string =
  fromUnix(t).local.format("ddd MMM d")

proc clip(s: string; n: int): string =
  s.replace('\n', ' ').clipRunes(n)

proc tweetLink(t: Tweet): string =
  "/" & t.user.username & "/status/" & $t.id

proc sessionsLine(e: Edition): string =
  var parts: seq[string]
  for s in e.sessions:
    let benched = if s.benched: " (benched)" else: ""
    parts.add "session " & s.id & ": " & $s.requests & " req" & benched
  parts.join(" · ")

proc cappedLine(e: Edition): string =
  var capped: seq[string]
  for c in e.capped:
    let more = if c.estMissed > 0: " (~" & $c.estMissed & " more)" else: ""
    capped.add "@" & c.username & more
  "Capped at the page limit: " & capped.join(", ")

proc fetchLine(e: Edition): string =
  result = $e.tweets & " tweets from " & $e.accounts & " accounts · " & $e.fetched & " fetched"
  if e.skipped > 0:
    result &= " · " & $e.skipped & " unchanged"
  if e.fetched + e.skipped < e.totalAccounts:
    result &= " (of " & $e.totalAccounts & ")"

proc renderNextEdition*(nextAt: int64): VNode =
  buildHtml(tdiv(class="edition-next")):
    if nextAt > 0:
      text "Next edition ≈ " & clock(nextAt)

proc renderOverview*(e: Edition; tweets: Table[string, Tweet]; nextAt: int64;
                     collapsible = true): VNode =
  buildHtml(tdiv(class="edition-overview-container")):
    details(class="edition-overview", open="", `data-edition`=e.id,
            `data-collapsible`=(if collapsible: "true" else: "")):
      summary(class="edition-header"):
        span(class="edition-title"): text editionTitle(e.slot)
        span(class="edition-span"):
          text " · " & day(e.publishedAt) & " · " & clock(e.windowStart) & " → " & clock(e.publishedAt)
      tdiv(class="edition-meta"):
        text fetchLine(e)
        if e.capped.len > 0:
          text " · " & $e.capped.len & " capped"
        if e.status != "complete":
          span(class="edition-status-" & e.status): text " · " & e.status

      if e.topics.len > 0:
        tdiv(class="edition-section edition-topics"):
          h3: text "Talked about"
          for topic in e.topics:
            tdiv(class="edition-topic"):
              strong: text topic.title
              if topic.continuing:
                span(class="edition-continuing"): text " (continuing)"
              p: text topic.summary
              tdiv(class="edition-chips"):
                for id in topic.tweetIds:
                  if id in tweets:
                    let t = tweets[id]
                    a(class="edition-chip", href=tweetLink(t)): text "@" & t.user.username

      tdiv(class="edition-section edition-lists"):
        h3: text "By list"
        for l in e.lists:
          if l.newCount == 0: continue
          tdiv(class="edition-list"):
            let href = if l.name == "default": "/" else: "/?list=" & encodeUrl(l.name, usePlus=false)
            a(class="edition-list-name", href=href):
              text (if l.name == "default": "Default" else: l.name)
            text " · " & $l.newCount & " new from " & $l.activeAccounts & " accounts"
            ul(class="edition-top"):
              for id in l.topTweetIds:
                if id in tweets:
                  let t = tweets[id]
                  li:
                    a(href=tweetLink(t)):
                      strong: text "@" & t.user.username
                      text ": " & clip(t.text, 140)
                    span(class="edition-likes"): text " ♥ " & $t.stats.likes

      if e.busiest.len > 0:
        tdiv(class="edition-section edition-busiest"):
          text "Busiest: "
          for i, b in e.busiest:
            if i > 0: text " · "
            a(href="/" & b.username): text "@" & b.username
            text " " & $b.count

      tdiv(class="edition-section edition-health"):
        text sessionsLine(e)
        if e.error.len > 0:
          tdiv: text "Error: " & e.error
        if e.missing.len > 0:
          tdiv: text "Missing: @" & e.missing.join(", @")
        if e.unavailable.len > 0:
          tdiv: text "No tweets or not found: @" & e.unavailable.join(", @")
        if e.capped.len > 0:
          tdiv: text cappedLine(e)
        if e.topicsError.len > 0:
          tdiv: text "Talked about unavailable: " & e.topicsError
        tdiv:
          a(href="/editions"): text "Past editions"
      if collapsible:
        renderNextEdition(nextAt)
    if collapsible:
      script(type="text/javascript"): verbatim dismissScript

proc renderEditionsList*(editions: seq[Edition]): VNode =
  buildHtml(tdiv(class="timeline-container editions-list")):
    tdiv(class="timeline-header"):
      h2: text "Past editions"
    if editions.len == 0:
      p: text "No editions yet."
    ul:
      for e in editions:
        li:
          a(href="/editions/" & e.id):
            text editionTitle(e.slot) & " · " & day(e.publishedAt) & " " & clock(e.publishedAt)
          text " · " & $e.tweets & " tweets · " & e.status
