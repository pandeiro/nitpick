# SPDX-License-Identifier: AGPL-3.0-only
import json
import karax/[karaxdsl, vdom]

proc renderStats*(statsJson: JsonNode): VNode =
  buildHtml(tdiv(class="timeline-container stats-container")):
    tdiv(class="timeline-header"):
      h2: text "Instance Stats"

    # ── Feed Status ──
    let feed = statsJson{"feed"}
    if feed.kind != JNull:
      tdiv(class="stats-section"):
        h3: text "Feed Status"
        table(class="stats-table"):
          tbody:
            tr:
              td: text "Tweets Stored"
              td: text $feed{"tweetCount"}.getInt()
            tr:
              td: text "Following"
              td: text $feed{"followingCount"}.getInt()
            tr:
              td: text "Last Edition"
              td: text feed{"lastEdition"}.getStr()

    # ── Lists ──
    if feed.kind != JNull and feed{"lists"}.kind == JArray and feed{"lists"}.len > 0:
      tdiv(class="stats-section"):
        h3: text "Following Lists"
        table(class="stats-table"):
          thead:
            tr:
              th: text "List"
              th: text "Members"
              th: text "Tweets Stored"
          tbody:
            for lst in feed{"lists"}.items:
              tr:
                td: text lst{"name"}.getStr()
                td: text $lst{"members"}.getInt()
                td: text $lst{"tweets"}.getInt()

    # ── Edition Sessions ──
    let editions = statsJson{"editions"}
    if editions.kind == JObject and editions{"sessions"}.len > 0:
      tdiv(class="stats-section"):
        h3: text "Edition Sessions"
        table(class="stats-table"):
          thead:
            tr:
              th: text "Session"
              th: text "State"
              th: text "Strikes"
              th: text "Requests Today"
          tbody:
            for s in editions{"sessions"}.items:
              tr:
                td: text s{"id"}.getStr()
                td: text s{"state"}.getStr()
                td: text $s{"strikes"}.getInt()
                td: text $s{"requests_today"}.getInt()

    # ── Sessions ──
    let sessions = statsJson{"sessions"}
    if sessions.kind != JNull:
      tdiv(class="stats-section"):
        h3: text "Session Pool"
        table(class="stats-table"):
          tbody:
            tr:
              td: text "Total Sessions"
              td: text $sessions{"total"}.getInt()
            tr:
              td: text "Limited Sessions"
              td: text $sessions{"limited"}.getInt()
            tr:
              td: text "Oldest Session"
              td: text sessions{"oldest"}.getStr()
            tr:
              td: text "Newest Session"
              td: text sessions{"newest"}.getStr()

    # ── API Requests (per endpoint) ──
    let requests = statsJson{"requests"}
    if requests.kind != JNull and requests{"apis"}.kind == JObject:
      tdiv(class="stats-section"):
        h3: text "API Requests (since last reset)"
        let apis = requests{"apis"}
        if apis.kind == JObject and apis.len > 0:
          table(class="stats-table"):
            thead:
              tr:
                th: text "API"
                th: text "Requests"
            tbody:
              for api, count in apis.pairs:
                tr:
                  td: code: text api
                  td: text $count.getInt()
