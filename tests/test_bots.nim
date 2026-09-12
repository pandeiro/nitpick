import bots

doAssert isCrawlerBot("Mozilla/5.0 (compatible; GPTBot/1.3; +https://openai.com/gptbot)")
doAssert isCrawlerBot("Mozilla/5.0 AppleWebKit/537.36 (KHTML, like Gecko; compatible; OAI-SearchBot/1.0; +https://openai.com/searchbot)")
doAssert isCrawlerBot("Mozilla/5.0 (compatible; Google-Extended; +http://www.google.com/bot.html)")
doAssert isCrawlerBot("Mozilla/5.0 AppleWebKit/537.36 (KHTML, like Gecko; compatible; ClaudeBot/1.0; +claudebot@anthropic.com)")
doAssert isCrawlerBot("Mozilla/5.0 (compatible; Qwenbot/1.0; +https://qwen.alibaba.com/)")
doAssert isCrawlerBot("Mozilla/5.0 (compatible; Kimi-SearchBot/1.0; +https://kimi.ai/)")
doAssert isCrawlerBot("CCBot/2.0 (https://commoncrawl.org/faq/)")
doAssert isCrawlerBot("Mozilla/5.0 (compatible; Amazonbot/0.1; +https://developer.amazon.com/support/amazonbot)")
doAssert isCrawlerBot("Mozilla/5.0 (compatible; meta-externalagent/1.1 (+https://developers.facebook.com/docs/sharing/webmasters/crawler))")
doAssert isCrawlerBot("DuckAssistBot/1.1 (https://duckduckgo.com/duckassistbot)")

doAssert not isCrawlerBot("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/142.0.0.0 Safari/537.36")
doAssert not isCrawlerBot("Mozilla/5.0 (Linux; Android 10; K) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/152.0.0.0 Mobile Safari/537.36")
doAssert not isCrawlerBot("Twitterbot/1.0")
doAssert not isCrawlerBot("Better Stack Better Uptime Bot Mozilla/5.0 (Windows NT 10.0; Win64; x64)")
doAssert not isCrawlerBot("")

echo "bots OK"
