# SPDX-License-Identifier: AGPL-3.0-only
import strutils
import types

const crawlerMarks* = [
  # AI training / RAG crawlers observed hitting this instance (Sep 2026).
  # Deliberately specific substrings: never match generic "bot", so link
  # preview fetchers (Twitterbot) and uptime monitors keep working.
  "gptbot", "chatgpt-user", "oai-searchbot",
  "google-extended",
  "claudebot", "claude-user", "claude-searchbot",
  "qwenbot", "kimi", "hunyuan", "grokbot",
  "ccbot", "commoncrawl",
  "amazonbot", "applebot", "bytespider", "perplexitybot",
  "duckassistbot", "bravebot", "baiduspider",
  "facebookexternalhit", "meta-externalagent", "meta-externalfetcher",
  "meta-webindexer", "meta-externalads",
  "yandexbot", "semrushbot", "ahrefsbot", "mj12bot", "dotbot"
]

proc isCrawlerBot*(ua: string): bool =
  let lower = ua.toLowerAscii()
  for mark in crawlerMarks:
    if mark in lower:
      return true

template requestUserAgent*(): string {.dirty.} =
  request.headers.getOrDefault("user-agent",
    request.headers.getOrDefault("User-Agent"))

template blockCrawlers*(cfg: Config) {.dirty.} =
  let crawlerUa = requestUserAgent()
  if crawlerUa.len > 0 and isCrawlerBot(crawlerUa):
    resp Http403, showError("Automated crawling is disabled on this instance.", cfg)

template blockCrawlersJson*() {.dirty.} =
  let crawlerUa = requestUserAgent()
  if crawlerUa.len > 0 and isCrawlerBot(crawlerUa):
    respJson(errorJson("FORBIDDEN", "Automated crawling is disabled on this instance."), Http403)
