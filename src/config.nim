# SPDX-License-Identifier: AGPL-3.0-only
import parsecfg except Config
import types, strutils, os

proc get*[T](config: parseCfg.Config; section, key: string; default: T): T =
  let val = config.getSectionValue(section, key)
  if val.len == 0: return default

  when T is int: parseInt(val)
  elif T is float: parseFloat(val)
  elif T is bool: parseBool(val)
  elif T is string: val

proc getConfig*(path: string): (Config, parseCfg.Config) =
  var cfg = loadConfig(path)

  let masterRss = cfg.get("Config", "enableRSS", true)

  let conf = Config(
    # Server
    address: cfg.get("Server", "address", "0.0.0.0"),
    port: cfg.get("Server", "port", 8080),
    useHttps: cfg.get("Server", "https", true),
    httpMaxConns: cfg.get("Server", "httpMaxConnections", 100),
    staticDir: cfg.get("Server", "staticDir", "./public"),
    logo: cfg.get("Server", "logo", "logo.jpg"),
    favicon: cfg.get("Server", "favicon", "favicon.ico"),
    title: cfg.get("Server", "title", "Nitter"),
    hostname: cfg.get("Server", "hostname", "nitter.net"),

    # Cache
    listCacheTime: cfg.get("Cache", "listMinutes", 120),
    rssCacheTime: cfg.get("Cache", "rssMinutes", 10),

    redisHost: getEnv("REDIS_HOST", cfg.get("Cache", "redisHost", "localhost")),
    redisPort: cfg.get("Cache", "redisPort", 6379),
    redisConns: cfg.get("Cache", "redisConnections", 20),
    redisMaxConns: cfg.get("Cache", "redisMaxConnections", 30),
    redisPassword: cfg.get("Cache", "redisPassword", ""),

    # Config
    hmacKey: cfg.get("Config", "hmacKey", "secretkey"),
    base64Media: cfg.get("Config", "base64Media", false),
    minTokens: cfg.get("Config", "tokenCount", 10),
    enableRSSUserTweets: masterRss and cfg.get("Config", "enableRSSUserTweets", true),
    enableRSSUserReplies: masterRss and cfg.get("Config", "enableRSSUserReplies", true),
    enableRSSUserMedia: masterRss and cfg.get("Config", "enableRSSUserMedia", true),
    enableRSSSearch: masterRss and cfg.get("Config", "enableRSSSearch", true),
    enableRSSList: masterRss and cfg.get("Config", "enableRSSList", true),
    enableDebug: cfg.get("Config", "enableDebug", false),
    proxy: cfg.get("Config", "proxy", ""),
    proxyAuth: cfg.get("Config", "proxyAuth", ""),
    apiProxy: cfg.get("Config", "apiProxy", ""),
    disableTid: cfg.get("Config", "disableTid", false),
    maxConcurrentReqs: cfg.get("Config", "maxConcurrentReqs", 2),

    # Editions
    editionsEnabled: cfg.get("Editions", "enabled", false),
    editionTimes: cfg.get("Editions", "times", "08:30,12:00,18:00"),
    editionBufferMinutes: cfg.get("Editions", "bufferMinutes", 5),
    editionJitterMinutes: cfg.get("Editions", "jitterMinutes", 8),
    editionMinGapSeconds: cfg.get("Editions", "minGapSeconds", 15),
    editionMaxGapSeconds: cfg.get("Editions", "maxGapSeconds", 40),
    editionPaceMultiplier: cfg.get("Editions", "paceMultiplier", 1.0),
    editionActiveSessions: cfg.get("Editions", "activeSessions", 0),
    editionMaxPages: cfg.get("Editions", "maxPages", 3),
    editionRetentionDays: cfg.get("Editions", "retentionDays", 7),
    editionProbeMode: cfg.get("Editions", "probeMode", "off"),
    editionAdminToken: cfg.get("Editions", "adminToken", ""),

    # LLM
    llmEnabled: cfg.get("LLM", "enabled", false),
    llmBaseUrl: cfg.get("LLM", "baseUrl", "https://opencode.ai/inference/go/openai/v1"),
    llmModel: cfg.get("LLM", "model", "deepseek-v4.1-flash"),
    llmApiKey: getEnv("NITPICK_LLM_API_KEY"),
    llmMaxInputTokens: cfg.get("LLM", "maxInputTokens", 40000),
    llmTimeoutSeconds: cfg.get("LLM", "timeoutSeconds", 60),
    llmIncludePreviousSummary: cfg.get("LLM", "includePreviousSummary", true)
  )

  return (conf, cfg)
