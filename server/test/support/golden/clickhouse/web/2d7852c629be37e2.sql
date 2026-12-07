WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts,
     toDateTime64(toStartOfDay(subtractDays(toTimeZone(now_ts, {tz:String}), 14), {tz:String}), 3, 'UTC') AS from_ts,
     least(now_ts + toIntervalMillisecond(1), now_ts + toIntervalMillisecond(1)) AS to_ts,
     toTimeZone(toDateTime(toStartOfInterval(from_ts, INTERVAL 1 HOUR, 'UTC')), {tz:String}) AS from_fill,
     toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill
SELECT p.pvs, p.vis, s.ses, s.bounces, s.avg_dur
FROM (SELECT count() AS pvs, uniq(ket_canon(user_id)) AS vis FROM ket.events WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < to_ts AND event = '$pageview' AND is_bot = 0 AND (browser = {p0:String}) AND startsWith(pathname, {p1:String})) AS p
CROSS JOIN (
  SELECT count() AS ses, countIf(bounce) AS bounces, avg(dur_ms) / 1000 AS avg_dur FROM (SELECT ket_canon(any(user_id)) AS u, min(start_ts) AS st, max(end_ts) AS et,
         sum(pageview_count) AS pv, sum(screen_count) AS sc, max(is_bot) AS bot,
         toUnixTimestamp64Milli(et) - toUnixTimestamp64Milli(st) AS dur_ms,
         pv + sc <= 1 AND dur_ms < 10000 AS bounce, session_id IN (SELECT session_id FROM ket.events WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < addDays(to_ts, 1) AND session_id != toUUID('00000000-0000-0000-0000-000000000000') AND ((event = {p4:String}) OR (event = '$pageview' AND match(pathname, {p5:String}))) AND (browser = {p2:String}) AND startsWith(pathname, {p3:String})) AS conv,
         argMinMerge(entry_page) AS ep, argMaxMerge(exit_page) AS xp,
         if(ep = '', argMinMerge(entry_pathname), ep) AS d_entry,
         if(xp = '', path(argMaxMerge(exit_url)), xp) AS d_exit,
         argMinMerge(referring_domain) AS d_ref, argMinMerge(utm_source) AS d_src,
         argMinMerge(utm_medium) AS d_med, argMinMerge(utm_campaign) AS d_cmp,
         argMinMerge(utm_content) AS d_cnt, argMinMerge(utm_term) AS d_trm,
         argMinMerge(click_id) AS d_click, multiIf((d_ref = '' AND d_src = '' AND d_med = '' AND d_click = ''), 'Direct', ((has(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) AND match(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')), 'Paid Shopping', (has(['gclid', 'gbraid', 'wbraid', 'msclkid'], d_click) OR ((has(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) AND match(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$'))), 'Paid Search', (has(['ttclid', 'li_fat_id', 'twclid'], d_click) OR ((has(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) AND match(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$'))), 'Paid Social', ((has(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) AND match(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')), 'Paid Video', (has(['display', 'banner', 'expandable', 'interstitial', 'cpm'], lower(d_med))), 'Display', (match(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')), 'Paid Other', ((has(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]))), 'Organic Shopping', ((has(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) OR has(['social', 'social-network', 'social-media', 'sm', 'social_network', 'social_media'], lower(d_med)) OR d_click = 'fbclid'), 'Organic Social', ((has(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) OR match(lower(d_med), 'video')), 'Organic Video', (has(['chatgpt.com', 'chat.openai.com', 'perplexity.ai', 'gemini.google.com', 'claude.ai', 'copilot.microsoft.com', 'deepseek.com', 'meta.ai', 'grok.com', 'you.com', 'phind.com'], replaceRegexpOne(lower(d_ref), '^www[.]', '')) OR has(['chatgpt.com', 'chat.openai.com', 'perplexity.ai', 'gemini.google.com', 'claude.ai', 'copilot.microsoft.com', 'deepseek.com', 'meta.ai', 'grok.com', 'you.com', 'phind.com'], replaceRegexpOne(lower(d_src), '^www[.]', '')) OR has(['chatgpt', 'openai', 'perplexity', 'claude', 'gemini', 'copilot', 'deepseek', 'grok', 'phind'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])), 'AI Assistant', ((has(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) OR lower(d_med) = 'organic'), 'Organic Search', ((has(['email', 'e-mail', 'mail', 'newsletter', 'gmail', 'outlook'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['email', 'e-mail', 'mail', 'newsletter', 'gmail', 'outlook'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) OR has(['email', 'e-mail', 'e_mail', 'newsletter'], lower(d_med))), 'Email', (lower(d_med) = 'affiliate'), 'Affiliate', (lower(d_src) = 'sms' OR lower(d_med) = 'sms'), 'SMS', (endsWith(lower(d_med), 'push') OR match(lower(d_med), 'mobile|notification')), 'Push', (d_ref != '' OR has(['referral', 'app', 'link'], lower(d_med))), 'Referral', 'Unknown') AS d_chan,
         argMinMerge(device_type) AS d_dev, argMinMerge(browser) AS d_brw, argMinMerge(os) AS d_os,
         argMinMerge(screen) AS d_scr, argMinMerge(country_code) AS d_ctry,
         argMinMerge(region) AS d_reg, argMinMerge(city) AS d_city, argMinMerge(locale) AS d_lang,
         argMinMerge(host) AS d_host
  FROM ket.sessions
  WHERE env_id = {env:UUID}
    AND toDate(UUIDv7ToDateTime(session_id)) IN (SELECT toDate(UUIDv7ToDateTime(session_id)) FROM (SELECT session_id FROM ket.events WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < addDays(to_ts, 1) AND session_id != toUUID('00000000-0000-0000-0000-000000000000') AND event = '$pageview' AND (browser = {p2:String}) AND startsWith(pathname, {p3:String})))
    AND session_id IN (SELECT session_id FROM ket.events WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < addDays(to_ts, 1) AND session_id != toUUID('00000000-0000-0000-0000-000000000000') AND event = '$pageview' AND (browser = {p2:String}) AND startsWith(pathname, {p3:String}))
  GROUP BY session_id
  HAVING st >= from_ts AND st < to_ts AND pv > 0 AND bot = 0
)
) AS s

-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1775822400000
-- p0 = "Firefox"
-- p1 = "/docs"
-- p2 = "Firefox"
-- p3 = "/docs"
-- p4 = "signup"
-- p5 = "^/pricing/.*$"
-- tz = "Europe/Rome"
-- setting readonly = 2
-- setting max_execution_time = 30
-- setting max_memory_usage = 2000000000
-- setting max_bytes_before_external_group_by = 1000000000
-- setting max_bytes_before_external_sort = 1000000000
-- setting max_rows_to_read = 5000000000
-- setting max_result_rows = 50000
-- setting result_overflow_mode = "throw"
-- setting max_threads = 0
-- setting use_query_cache = 0
-- setting json_type_escape_dots_in_keys = 1
-- setting log_comment = "{\"op\":\"insights.query\",\"request_id\":null,\"env_id\":\"00000000-0000-0000-0000-0000000000e1\"}"

-- next statement
WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts,
     toDateTime64(toStartOfDay(subtractDays(toTimeZone(now_ts, {tz:String}), 14), {tz:String}), 3, 'UTC') AS from_ts,
     least(now_ts + toIntervalMillisecond(1), now_ts + toIntervalMillisecond(1)) AS to_ts,
     toTimeZone(toDateTime(toStartOfInterval(from_ts, INTERVAL 1 HOUR, 'UTC')), {tz:String}) AS from_fill,
     toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill
SELECT toUnixTimestamp(b) AS ts, formatDateTime(b, '%Y-%m-%dT%H:%i:%S%z', {tz:String}) AS bucket, pvs, vis, ses
FROM (
  SELECT b, sum(pvs) AS pvs, sum(vis) AS vis, sum(ses) AS ses FROM (
    SELECT toDateTime(toTimeZone(toDateTime(toStartOfInterval(ts, INTERVAL 1 HOUR, 'UTC')), {tz:String}), {tz:String}) AS b, toUInt64(count()) AS pvs, toUInt64(uniq(ket_canon(user_id))) AS vis, toUInt64(0) AS ses
    FROM ket.events WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < to_ts AND event = '$pageview' AND is_bot = 0 AND (browser = {p0:String}) AND startsWith(pathname, {p1:String}) GROUP BY b
    UNION ALL
    SELECT toDateTime(toTimeZone(toDateTime(toStartOfInterval(st, INTERVAL 1 HOUR, 'UTC')), {tz:String}), {tz:String}) AS b, toUInt64(0) AS pvs, toUInt64(0) AS vis, toUInt64(count()) AS ses
    FROM (SELECT ket_canon(any(user_id)) AS u, min(start_ts) AS st, max(end_ts) AS et,
         sum(pageview_count) AS pv, sum(screen_count) AS sc, max(is_bot) AS bot,
         toUnixTimestamp64Milli(et) - toUnixTimestamp64Milli(st) AS dur_ms,
         pv + sc <= 1 AND dur_ms < 10000 AS bounce, session_id IN (SELECT session_id FROM ket.events WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < addDays(to_ts, 1) AND session_id != toUUID('00000000-0000-0000-0000-000000000000') AND ((event = {p4:String}) OR (event = '$pageview' AND match(pathname, {p5:String}))) AND (browser = {p2:String}) AND startsWith(pathname, {p3:String})) AS conv,
         argMinMerge(entry_page) AS ep, argMaxMerge(exit_page) AS xp,
         if(ep = '', argMinMerge(entry_pathname), ep) AS d_entry,
         if(xp = '', path(argMaxMerge(exit_url)), xp) AS d_exit,
         argMinMerge(referring_domain) AS d_ref, argMinMerge(utm_source) AS d_src,
         argMinMerge(utm_medium) AS d_med, argMinMerge(utm_campaign) AS d_cmp,
         argMinMerge(utm_content) AS d_cnt, argMinMerge(utm_term) AS d_trm,
         argMinMerge(click_id) AS d_click, multiIf((d_ref = '' AND d_src = '' AND d_med = '' AND d_click = ''), 'Direct', ((has(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) AND match(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')), 'Paid Shopping', (has(['gclid', 'gbraid', 'wbraid', 'msclkid'], d_click) OR ((has(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) AND match(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$'))), 'Paid Search', (has(['ttclid', 'li_fat_id', 'twclid'], d_click) OR ((has(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) AND match(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$'))), 'Paid Social', ((has(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) AND match(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')), 'Paid Video', (has(['display', 'banner', 'expandable', 'interstitial', 'cpm'], lower(d_med))), 'Display', (match(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')), 'Paid Other', ((has(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]))), 'Organic Shopping', ((has(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) OR has(['social', 'social-network', 'social-media', 'sm', 'social_network', 'social_media'], lower(d_med)) OR d_click = 'fbclid'), 'Organic Social', ((has(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) OR match(lower(d_med), 'video')), 'Organic Video', (has(['chatgpt.com', 'chat.openai.com', 'perplexity.ai', 'gemini.google.com', 'claude.ai', 'copilot.microsoft.com', 'deepseek.com', 'meta.ai', 'grok.com', 'you.com', 'phind.com'], replaceRegexpOne(lower(d_ref), '^www[.]', '')) OR has(['chatgpt.com', 'chat.openai.com', 'perplexity.ai', 'gemini.google.com', 'claude.ai', 'copilot.microsoft.com', 'deepseek.com', 'meta.ai', 'grok.com', 'you.com', 'phind.com'], replaceRegexpOne(lower(d_src), '^www[.]', '')) OR has(['chatgpt', 'openai', 'perplexity', 'claude', 'gemini', 'copilot', 'deepseek', 'grok', 'phind'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])), 'AI Assistant', ((has(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) OR lower(d_med) = 'organic'), 'Organic Search', ((has(['email', 'e-mail', 'mail', 'newsletter', 'gmail', 'outlook'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['email', 'e-mail', 'mail', 'newsletter', 'gmail', 'outlook'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) OR has(['email', 'e-mail', 'e_mail', 'newsletter'], lower(d_med))), 'Email', (lower(d_med) = 'affiliate'), 'Affiliate', (lower(d_src) = 'sms' OR lower(d_med) = 'sms'), 'SMS', (endsWith(lower(d_med), 'push') OR match(lower(d_med), 'mobile|notification')), 'Push', (d_ref != '' OR has(['referral', 'app', 'link'], lower(d_med))), 'Referral', 'Unknown') AS d_chan,
         argMinMerge(device_type) AS d_dev, argMinMerge(browser) AS d_brw, argMinMerge(os) AS d_os,
         argMinMerge(screen) AS d_scr, argMinMerge(country_code) AS d_ctry,
         argMinMerge(region) AS d_reg, argMinMerge(city) AS d_city, argMinMerge(locale) AS d_lang,
         argMinMerge(host) AS d_host
  FROM ket.sessions
  WHERE env_id = {env:UUID}
    AND toDate(UUIDv7ToDateTime(session_id)) IN (SELECT toDate(UUIDv7ToDateTime(session_id)) FROM (SELECT session_id FROM ket.events WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < addDays(to_ts, 1) AND session_id != toUUID('00000000-0000-0000-0000-000000000000') AND event = '$pageview' AND (browser = {p2:String}) AND startsWith(pathname, {p3:String})))
    AND session_id IN (SELECT session_id FROM ket.events WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < addDays(to_ts, 1) AND session_id != toUUID('00000000-0000-0000-0000-000000000000') AND event = '$pageview' AND (browser = {p2:String}) AND startsWith(pathname, {p3:String}))
  GROUP BY session_id
  HAVING st >= from_ts AND st < to_ts AND pv > 0 AND bot = 0
) GROUP BY b
  )
  GROUP BY b
  ORDER BY b WITH FILL FROM from_fill TO to_fill STEP INTERVAL 1 HOUR
)

-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1775822400000
-- p0 = "Firefox"
-- p1 = "/docs"
-- p2 = "Firefox"
-- p3 = "/docs"
-- p4 = "signup"
-- p5 = "^/pricing/.*$"
-- tz = "Europe/Rome"
-- setting readonly = 2
-- setting max_execution_time = 30
-- setting max_memory_usage = 2000000000
-- setting max_bytes_before_external_group_by = 1000000000
-- setting max_bytes_before_external_sort = 1000000000
-- setting max_rows_to_read = 5000000000
-- setting max_result_rows = 50000
-- setting result_overflow_mode = "throw"
-- setting max_threads = 0
-- setting use_query_cache = 0
-- setting json_type_escape_dots_in_keys = 1
-- setting log_comment = "{\"op\":\"insights.query\",\"request_id\":null,\"env_id\":\"00000000-0000-0000-0000-0000000000e1\"}"

-- next statement
WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts,
     toDateTime64(toStartOfDay(subtractDays(toTimeZone(now_ts, {tz:String}), 14), {tz:String}), 3, 'UTC') AS from_ts,
     least(now_ts + toIntervalMillisecond(1), now_ts + toIntervalMillisecond(1)) AS to_ts,
     toTimeZone(toDateTime(toStartOfInterval(from_ts, INTERVAL 1 HOUR, 'UTC')), {tz:String}) AS from_fill,
     toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill
SELECT pathname AS value, uniq(ket_canon(user_id)) AS vis, count() AS pvs
FROM ket.events WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < to_ts AND event = '$pageview' AND is_bot = 0 AND (browser = {p0:String}) AND startsWith(pathname, {p1:String})
GROUP BY value ORDER BY vis DESC, pvs DESC, value LIMIT 10

-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1775822400000
-- p0 = "Firefox"
-- p1 = "/docs"
-- tz = "Europe/Rome"
-- setting readonly = 2
-- setting max_execution_time = 30
-- setting max_memory_usage = 2000000000
-- setting max_bytes_before_external_group_by = 1000000000
-- setting max_bytes_before_external_sort = 1000000000
-- setting max_rows_to_read = 5000000000
-- setting max_result_rows = 50000
-- setting result_overflow_mode = "throw"
-- setting max_threads = 0
-- setting use_query_cache = 0
-- setting json_type_escape_dots_in_keys = 1
-- setting log_comment = "{\"op\":\"insights.query\",\"request_id\":null,\"env_id\":\"00000000-0000-0000-0000-0000000000e1\"}"

-- next statement
WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts,
     toDateTime64(toStartOfDay(subtractDays(toTimeZone(now_ts, {tz:String}), 14), {tz:String}), 3, 'UTC') AS from_ts,
     least(now_ts + toIntervalMillisecond(1), now_ts + toIntervalMillisecond(1)) AS to_ts,
     toTimeZone(toDateTime(toStartOfInterval(from_ts, INTERVAL 1 HOUR, 'UTC')), {tz:String}) AS from_fill,
     toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill
SELECT d.1 AS dim, d.2 AS value, uniq(u) AS vis, count() AS ses, countIf(bounce) AS bounces,
       countIf(conv) AS convs
FROM (SELECT ket_canon(any(user_id)) AS u, min(start_ts) AS st, max(end_ts) AS et,
         sum(pageview_count) AS pv, sum(screen_count) AS sc, max(is_bot) AS bot,
         toUnixTimestamp64Milli(et) - toUnixTimestamp64Milli(st) AS dur_ms,
         pv + sc <= 1 AND dur_ms < 10000 AS bounce, session_id IN (SELECT session_id FROM ket.events WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < addDays(to_ts, 1) AND session_id != toUUID('00000000-0000-0000-0000-000000000000') AND ((event = {p2:String}) OR (event = '$pageview' AND match(pathname, {p3:String}))) AND (browser = {p0:String}) AND startsWith(pathname, {p1:String})) AS conv,
         argMinMerge(entry_page) AS ep, argMaxMerge(exit_page) AS xp,
         if(ep = '', argMinMerge(entry_pathname), ep) AS d_entry,
         if(xp = '', path(argMaxMerge(exit_url)), xp) AS d_exit,
         argMinMerge(referring_domain) AS d_ref, argMinMerge(utm_source) AS d_src,
         argMinMerge(utm_medium) AS d_med, argMinMerge(utm_campaign) AS d_cmp,
         argMinMerge(utm_content) AS d_cnt, argMinMerge(utm_term) AS d_trm,
         argMinMerge(click_id) AS d_click, multiIf((d_ref = '' AND d_src = '' AND d_med = '' AND d_click = ''), 'Direct', ((has(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) AND match(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')), 'Paid Shopping', (has(['gclid', 'gbraid', 'wbraid', 'msclkid'], d_click) OR ((has(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) AND match(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$'))), 'Paid Search', (has(['ttclid', 'li_fat_id', 'twclid'], d_click) OR ((has(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) AND match(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$'))), 'Paid Social', ((has(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) AND match(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')), 'Paid Video', (has(['display', 'banner', 'expandable', 'interstitial', 'cpm'], lower(d_med))), 'Display', (match(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')), 'Paid Other', ((has(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]))), 'Organic Shopping', ((has(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) OR has(['social', 'social-network', 'social-media', 'sm', 'social_network', 'social_media'], lower(d_med)) OR d_click = 'fbclid'), 'Organic Social', ((has(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) OR match(lower(d_med), 'video')), 'Organic Video', (has(['chatgpt.com', 'chat.openai.com', 'perplexity.ai', 'gemini.google.com', 'claude.ai', 'copilot.microsoft.com', 'deepseek.com', 'meta.ai', 'grok.com', 'you.com', 'phind.com'], replaceRegexpOne(lower(d_ref), '^www[.]', '')) OR has(['chatgpt.com', 'chat.openai.com', 'perplexity.ai', 'gemini.google.com', 'claude.ai', 'copilot.microsoft.com', 'deepseek.com', 'meta.ai', 'grok.com', 'you.com', 'phind.com'], replaceRegexpOne(lower(d_src), '^www[.]', '')) OR has(['chatgpt', 'openai', 'perplexity', 'claude', 'gemini', 'copilot', 'deepseek', 'grok', 'phind'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])), 'AI Assistant', ((has(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) OR lower(d_med) = 'organic'), 'Organic Search', ((has(['email', 'e-mail', 'mail', 'newsletter', 'gmail', 'outlook'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['email', 'e-mail', 'mail', 'newsletter', 'gmail', 'outlook'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) OR has(['email', 'e-mail', 'e_mail', 'newsletter'], lower(d_med))), 'Email', (lower(d_med) = 'affiliate'), 'Affiliate', (lower(d_src) = 'sms' OR lower(d_med) = 'sms'), 'SMS', (endsWith(lower(d_med), 'push') OR match(lower(d_med), 'mobile|notification')), 'Push', (d_ref != '' OR has(['referral', 'app', 'link'], lower(d_med))), 'Referral', 'Unknown') AS d_chan,
         argMinMerge(device_type) AS d_dev, argMinMerge(browser) AS d_brw, argMinMerge(os) AS d_os,
         argMinMerge(screen) AS d_scr, argMinMerge(country_code) AS d_ctry,
         argMinMerge(region) AS d_reg, argMinMerge(city) AS d_city, argMinMerge(locale) AS d_lang,
         argMinMerge(host) AS d_host
  FROM ket.sessions
  WHERE env_id = {env:UUID}
    AND toDate(UUIDv7ToDateTime(session_id)) IN (SELECT toDate(UUIDv7ToDateTime(session_id)) FROM (SELECT session_id FROM ket.events WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < addDays(to_ts, 1) AND session_id != toUUID('00000000-0000-0000-0000-000000000000') AND event = '$pageview' AND (browser = {p0:String}) AND startsWith(pathname, {p1:String})))
    AND session_id IN (SELECT session_id FROM ket.events WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < addDays(to_ts, 1) AND session_id != toUUID('00000000-0000-0000-0000-000000000000') AND event = '$pageview' AND (browser = {p0:String}) AND startsWith(pathname, {p1:String}))
  GROUP BY session_id
  HAVING st >= from_ts AND st < to_ts AND pv > 0 AND bot = 0
)
ARRAY JOIN [('entry_pages', toString(d_entry)), ('exit_pages', toString(d_exit)), ('referrers', toString(d_ref)), ('channel_types', toString(d_chan)), ('utm_sources', toString(d_src)), ('utm_mediums', toString(d_med)), ('utm_campaigns', toString(d_cmp)), ('utm_contents', toString(d_cnt)), ('utm_terms', toString(d_trm)), ('device_types', toString(d_dev)), ('browsers', toString(d_brw)), ('os', toString(d_os)), ('screen_sizes', toString(d_scr)), ('countries', toString(d_ctry)), ('regions', toString(concat(d_ctry, '\t', d_reg))), ('cities', toString(concat(d_ctry, '\t', d_city))), ('languages', toString(d_lang)), ('hostnames', toString(d_host))] AS d
GROUP BY dim, value
ORDER BY dim, vis DESC, ses DESC, value
LIMIT 10 BY dim

-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1775822400000
-- p0 = "Firefox"
-- p1 = "/docs"
-- p2 = "signup"
-- p3 = "^/pricing/.*$"
-- tz = "Europe/Rome"
-- setting readonly = 2
-- setting max_execution_time = 30
-- setting max_memory_usage = 2000000000
-- setting max_bytes_before_external_group_by = 1000000000
-- setting max_bytes_before_external_sort = 1000000000
-- setting max_rows_to_read = 5000000000
-- setting max_result_rows = 50000
-- setting result_overflow_mode = "throw"
-- setting max_threads = 0
-- setting use_query_cache = 0
-- setting json_type_escape_dots_in_keys = 1
-- setting log_comment = "{\"op\":\"insights.query\",\"request_id\":null,\"env_id\":\"00000000-0000-0000-0000-0000000000e1\"}"

-- next statement
WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts,
     toDateTime64(toStartOfDay(subtractDays(toTimeZone(now_ts, {tz:String}), 14), {tz:String}), 3, 'UTC') AS from_ts,
     least(now_ts + toIntervalMillisecond(1), now_ts + toIntervalMillisecond(1)) AS to_ts,
     toTimeZone(toDateTime(toStartOfInterval(from_ts, INTERVAL 1 HOUR, 'UTC')), {tz:String}) AS from_fill,
     toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill
SELECT * FROM (
  SELECT 1 AS overall, '' AS value, count() AS n, quantilesIf(0.5, 0.75, 0.9, 0.99)(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$lcp`)), NULL), 0), isNotNull(ifNotFinite(toFloat64OrNull(toString(properties.`$lcp`)), NULL))), count(ifNotFinite(toFloat64OrNull(toString(properties.`$lcp`)), NULL)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$lcp`)), NULL) <= 2500, 0)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$lcp`)), NULL) > 4000, 0)),
       quantilesIf(0.5, 0.75, 0.9, 0.99)(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$inp`)), NULL), 0), isNotNull(ifNotFinite(toFloat64OrNull(toString(properties.`$inp`)), NULL))), count(ifNotFinite(toFloat64OrNull(toString(properties.`$inp`)), NULL)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$inp`)), NULL) <= 200, 0)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$inp`)), NULL) > 500, 0)),
       quantilesIf(0.5, 0.75, 0.9, 0.99)(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$cls`)), NULL), 0), isNotNull(ifNotFinite(toFloat64OrNull(toString(properties.`$cls`)), NULL))), count(ifNotFinite(toFloat64OrNull(toString(properties.`$cls`)), NULL)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$cls`)), NULL) <= 0.1, 0)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$cls`)), NULL) > 0.25, 0)),
       quantilesIf(0.5, 0.75, 0.9, 0.99)(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$fcp`)), NULL), 0), isNotNull(ifNotFinite(toFloat64OrNull(toString(properties.`$fcp`)), NULL))), count(ifNotFinite(toFloat64OrNull(toString(properties.`$fcp`)), NULL)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$fcp`)), NULL) <= 1800, 0)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$fcp`)), NULL) > 3000, 0)),
       quantilesIf(0.5, 0.75, 0.9, 0.99)(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$ttfb`)), NULL), 0), isNotNull(ifNotFinite(toFloat64OrNull(toString(properties.`$ttfb`)), NULL))), count(ifNotFinite(toFloat64OrNull(toString(properties.`$ttfb`)), NULL)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$ttfb`)), NULL) <= 800, 0)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$ttfb`)), NULL) > 1800, 0))
  FROM ket.events WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < to_ts AND event = '$web_vitals' AND is_bot = 0 AND (browser = {p0:String}) AND startsWith(pathname, {p1:String})
  UNION ALL
  SELECT * FROM (
    SELECT 0 AS overall, pathname AS value, count() AS n, quantilesIf(0.5, 0.75, 0.9, 0.99)(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$lcp`)), NULL), 0), isNotNull(ifNotFinite(toFloat64OrNull(toString(properties.`$lcp`)), NULL))), count(ifNotFinite(toFloat64OrNull(toString(properties.`$lcp`)), NULL)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$lcp`)), NULL) <= 2500, 0)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$lcp`)), NULL) > 4000, 0)),
       quantilesIf(0.5, 0.75, 0.9, 0.99)(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$inp`)), NULL), 0), isNotNull(ifNotFinite(toFloat64OrNull(toString(properties.`$inp`)), NULL))), count(ifNotFinite(toFloat64OrNull(toString(properties.`$inp`)), NULL)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$inp`)), NULL) <= 200, 0)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$inp`)), NULL) > 500, 0)),
       quantilesIf(0.5, 0.75, 0.9, 0.99)(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$cls`)), NULL), 0), isNotNull(ifNotFinite(toFloat64OrNull(toString(properties.`$cls`)), NULL))), count(ifNotFinite(toFloat64OrNull(toString(properties.`$cls`)), NULL)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$cls`)), NULL) <= 0.1, 0)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$cls`)), NULL) > 0.25, 0)),
       quantilesIf(0.5, 0.75, 0.9, 0.99)(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$fcp`)), NULL), 0), isNotNull(ifNotFinite(toFloat64OrNull(toString(properties.`$fcp`)), NULL))), count(ifNotFinite(toFloat64OrNull(toString(properties.`$fcp`)), NULL)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$fcp`)), NULL) <= 1800, 0)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$fcp`)), NULL) > 3000, 0)),
       quantilesIf(0.5, 0.75, 0.9, 0.99)(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$ttfb`)), NULL), 0), isNotNull(ifNotFinite(toFloat64OrNull(toString(properties.`$ttfb`)), NULL))), count(ifNotFinite(toFloat64OrNull(toString(properties.`$ttfb`)), NULL)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$ttfb`)), NULL) <= 800, 0)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$ttfb`)), NULL) > 1800, 0))
    FROM ket.events WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < to_ts AND event = '$web_vitals' AND is_bot = 0 AND (browser = {p0:String}) AND startsWith(pathname, {p1:String})
    GROUP BY value ORDER BY n DESC, value LIMIT 10
  )
)
ORDER BY overall DESC, n DESC, value

-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1775822400000
-- p0 = "Firefox"
-- p1 = "/docs"
-- tz = "Europe/Rome"
-- setting readonly = 2
-- setting max_execution_time = 30
-- setting max_memory_usage = 2000000000
-- setting max_bytes_before_external_group_by = 1000000000
-- setting max_bytes_before_external_sort = 1000000000
-- setting max_rows_to_read = 5000000000
-- setting max_result_rows = 50000
-- setting result_overflow_mode = "throw"
-- setting max_threads = 0
-- setting use_query_cache = 0
-- setting json_type_escape_dots_in_keys = 1
-- setting log_comment = "{\"op\":\"insights.query\",\"request_id\":null,\"env_id\":\"00000000-0000-0000-0000-0000000000e1\"}"

-- next statement
WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts,
     toDateTime64(toStartOfDay(subtractDays(toTimeZone(now_ts, {tz:String}), 14), {tz:String}), 3, 'UTC') AS from_ts,
     least(now_ts + toIntervalMillisecond(1), now_ts + toIntervalMillisecond(1)) AS to_ts,
     toTimeZone(toDateTime(toStartOfInterval(from_ts, INTERVAL 1 HOUR, 'UTC')), {tz:String}) AS from_fill,
     toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill
SELECT * FROM (
  SELECT 1 AS overall, '' AS value, count() AS n, avgOrNull(ifNotFinite(toFloat64OrNull(toString(properties.`$prev_pageview_max_scroll_pct`)), NULL)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$prev_pageview_max_scroll_pct`)), NULL) >= 75, 0)), count(ifNotFinite(toFloat64OrNull(toString(properties.`$prev_pageview_max_scroll_pct`)), NULL)), avgOrNull(ifNotFinite(toFloat64OrNull(toString(properties.`$prev_pageview_duration_ms`)), NULL)) / 1000
  FROM ket.events WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < to_ts AND event = '$pageleave' AND is_bot = 0 AND (browser = {p0:String}) AND startsWith(pathname, {p1:String})
  UNION ALL
  SELECT * FROM (
    SELECT 0 AS overall, pathname AS value, count() AS n, avgOrNull(ifNotFinite(toFloat64OrNull(toString(properties.`$prev_pageview_max_scroll_pct`)), NULL)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$prev_pageview_max_scroll_pct`)), NULL) >= 75, 0)), count(ifNotFinite(toFloat64OrNull(toString(properties.`$prev_pageview_max_scroll_pct`)), NULL)), avgOrNull(ifNotFinite(toFloat64OrNull(toString(properties.`$prev_pageview_duration_ms`)), NULL)) / 1000
    FROM ket.events WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < to_ts AND event = '$pageleave' AND is_bot = 0 AND (browser = {p0:String}) AND startsWith(pathname, {p1:String})
    GROUP BY value ORDER BY n DESC, value LIMIT 10
  )
)
ORDER BY overall DESC, n DESC, value

-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1775822400000
-- p0 = "Firefox"
-- p1 = "/docs"
-- tz = "Europe/Rome"
-- setting readonly = 2
-- setting max_execution_time = 30
-- setting max_memory_usage = 2000000000
-- setting max_bytes_before_external_group_by = 1000000000
-- setting max_bytes_before_external_sort = 1000000000
-- setting max_rows_to_read = 5000000000
-- setting max_result_rows = 50000
-- setting result_overflow_mode = "throw"
-- setting max_threads = 0
-- setting use_query_cache = 0
-- setting json_type_escape_dots_in_keys = 1
-- setting log_comment = "{\"op\":\"insights.query\",\"request_id\":null,\"env_id\":\"00000000-0000-0000-0000-0000000000e1\"}"

-- next statement
WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts,
     toDateTime64(toStartOfDay(subtractDays(toTimeZone(now_ts, {tz:String}), 14), {tz:String}), 3, 'UTC') AS from_ts,
     least(now_ts + toIntervalMillisecond(1), now_ts + toIntervalMillisecond(1)) AS to_ts,
     toTimeZone(toDateTime(toStartOfInterval(from_ts, INTERVAL 1 HOUR, 'UTC')), {tz:String}) AS from_fill,
     toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill
SELECT extract(toString(properties.`$elements_chain`), 'href="(https?://[^"]+)"') AS value, uniq(ket_canon(user_id)) AS vis, count() AS clicks
FROM ket.events WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < to_ts AND event = '$autocapture' AND toString(properties.`$event_type`) = 'click' AND value != '' AND NOT has([domainWithoutWWW(url), replaceRegexpOne(toString(host), '^www[.]', ''), domainWithoutWWW(toString(properties.`$current_url`))], domainWithoutWWW(value)) AND is_bot = 0 AND (browser = {p0:String}) AND startsWith(pathname, {p1:String})
GROUP BY value ORDER BY vis DESC, clicks DESC, value LIMIT 10

-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1775822400000
-- p0 = "Firefox"
-- p1 = "/docs"
-- tz = "Europe/Rome"
-- setting readonly = 2
-- setting max_execution_time = 30
-- setting max_memory_usage = 2000000000
-- setting max_bytes_before_external_group_by = 1000000000
-- setting max_bytes_before_external_sort = 1000000000
-- setting max_rows_to_read = 5000000000
-- setting max_result_rows = 50000
-- setting result_overflow_mode = "throw"
-- setting max_threads = 0
-- setting use_query_cache = 0
-- setting json_type_escape_dots_in_keys = 1
-- setting log_comment = "{\"op\":\"insights.query\",\"request_id\":null,\"env_id\":\"00000000-0000-0000-0000-0000000000e1\"}"

-- next statement
WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts,
     toDateTime64(toStartOfDay(subtractDays(toTimeZone(now_ts, {tz:String}), 14), {tz:String}), 3, 'UTC') AS from_ts,
     least(now_ts + toIntervalMillisecond(1), now_ts + toIntervalMillisecond(1)) AS to_ts,
     toTimeZone(toDateTime(toStartOfInterval(from_ts, INTERVAL 1 HOUR, 'UTC')), {tz:String}) AS from_fill,
     toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill
SELECT pathname AS value, uniq(ket_canon(user_id)) AS vis, count() AS pvs
FROM ket.events WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < to_ts AND event = '$pageview' AND match(toString(properties.`$title`), '(^|[^0-9])404([^0-9]|$)|(?i:not found)') AND is_bot = 0 AND (browser = {p0:String}) AND startsWith(pathname, {p1:String})
GROUP BY value ORDER BY vis DESC, pvs DESC, value LIMIT 10

-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1775822400000
-- p0 = "Firefox"
-- p1 = "/docs"
-- tz = "Europe/Rome"
-- setting readonly = 2
-- setting max_execution_time = 30
-- setting max_memory_usage = 2000000000
-- setting max_bytes_before_external_group_by = 1000000000
-- setting max_bytes_before_external_sort = 1000000000
-- setting max_rows_to_read = 5000000000
-- setting max_result_rows = 50000
-- setting result_overflow_mode = "throw"
-- setting max_threads = 0
-- setting use_query_cache = 0
-- setting json_type_escape_dots_in_keys = 1
-- setting log_comment = "{\"op\":\"insights.query\",\"request_id\":null,\"env_id\":\"00000000-0000-0000-0000-0000000000e1\"}"

-- next statement
WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts,
     toDateTime64(toStartOfDay(subtractDays(toTimeZone(now_ts, {tz:String}), 14), {tz:String}), 3, 'UTC') AS from_ts,
     least(now_ts + toIntervalMillisecond(1), now_ts + toIntervalMillisecond(1)) AS to_ts,
     toTimeZone(toDateTime(toStartOfInterval(from_ts, INTERVAL 1 HOUR, 'UTC')), {tz:String}) AS from_fill,
     toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill
SELECT uniqIf(ket_canon(user_id), (event = {p0:String})), countIf((event = {p0:String})), uniqIf(ket_canon(user_id), (event = '$pageview' AND match(pathname, {p1:String}))), countIf((event = '$pageview' AND match(pathname, {p1:String}))) FROM ket.events WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < to_ts AND ((event = {p0:String}) OR (event = '$pageview' AND match(pathname, {p1:String}))) AND is_bot = 0 AND (browser = {p2:String}) AND startsWith(pathname, {p3:String})
-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1775822400000
-- p0 = "signup"
-- p1 = "^/pricing/.*$"
-- p2 = "Firefox"
-- p3 = "/docs"
-- tz = "Europe/Rome"
-- setting readonly = 2
-- setting max_execution_time = 30
-- setting max_memory_usage = 2000000000
-- setting max_bytes_before_external_group_by = 1000000000
-- setting max_bytes_before_external_sort = 1000000000
-- setting max_rows_to_read = 5000000000
-- setting max_result_rows = 50000
-- setting result_overflow_mode = "throw"
-- setting max_threads = 0
-- setting use_query_cache = 0
-- setting json_type_escape_dots_in_keys = 1
-- setting log_comment = "{\"op\":\"insights.query\",\"request_id\":null,\"env_id\":\"00000000-0000-0000-0000-0000000000e1\"}"

-- next statement
WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts,
     toDateTime64(toStartOfDay(subtractDays(toTimeZone(now_ts, {tz:String}), 14), {tz:String}), 3, 'UTC') AS from_cur,
     least(now_ts + toIntervalMillisecond(1), now_ts + toIntervalMillisecond(1)) AS to_cur,
     toDateTime64(toTimeZone(toDateTime(toStartOfInterval(fromUnixTimestamp64Milli(toUnixTimestamp64Milli(from_cur) - (toUnixTimestamp64Milli(to_cur) - toUnixTimestamp64Milli(from_cur)), 'UTC'), INTERVAL 1 HOUR, 'UTC')), {tz:String}), 3, 'UTC') AS from_ts,
     from_cur AS to_ts,
     toTimeZone(toDateTime(toStartOfInterval(from_ts, INTERVAL 1 HOUR, 'UTC')), {tz:String}) AS from_fill,
     toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill
SELECT p.pvs, p.vis, s.ses, s.bounces, s.avg_dur
FROM (SELECT count() AS pvs, uniq(ket_canon(user_id)) AS vis FROM ket.events WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < to_ts AND event = '$pageview' AND is_bot = 0 AND (browser = {p0:String}) AND startsWith(pathname, {p1:String})) AS p
CROSS JOIN (
  SELECT count() AS ses, countIf(bounce) AS bounces, avg(dur_ms) / 1000 AS avg_dur FROM (SELECT ket_canon(any(user_id)) AS u, min(start_ts) AS st, max(end_ts) AS et,
         sum(pageview_count) AS pv, sum(screen_count) AS sc, max(is_bot) AS bot,
         toUnixTimestamp64Milli(et) - toUnixTimestamp64Milli(st) AS dur_ms,
         pv + sc <= 1 AND dur_ms < 10000 AS bounce, session_id IN (SELECT session_id FROM ket.events WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < addDays(to_ts, 1) AND session_id != toUUID('00000000-0000-0000-0000-000000000000') AND ((event = {p4:String}) OR (event = '$pageview' AND match(pathname, {p5:String}))) AND (browser = {p2:String}) AND startsWith(pathname, {p3:String})) AS conv,
         argMinMerge(entry_page) AS ep, argMaxMerge(exit_page) AS xp,
         if(ep = '', argMinMerge(entry_pathname), ep) AS d_entry,
         if(xp = '', path(argMaxMerge(exit_url)), xp) AS d_exit,
         argMinMerge(referring_domain) AS d_ref, argMinMerge(utm_source) AS d_src,
         argMinMerge(utm_medium) AS d_med, argMinMerge(utm_campaign) AS d_cmp,
         argMinMerge(utm_content) AS d_cnt, argMinMerge(utm_term) AS d_trm,
         argMinMerge(click_id) AS d_click, multiIf((d_ref = '' AND d_src = '' AND d_med = '' AND d_click = ''), 'Direct', ((has(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) AND match(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')), 'Paid Shopping', (has(['gclid', 'gbraid', 'wbraid', 'msclkid'], d_click) OR ((has(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) AND match(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$'))), 'Paid Search', (has(['ttclid', 'li_fat_id', 'twclid'], d_click) OR ((has(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) AND match(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$'))), 'Paid Social', ((has(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) AND match(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')), 'Paid Video', (has(['display', 'banner', 'expandable', 'interstitial', 'cpm'], lower(d_med))), 'Display', (match(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')), 'Paid Other', ((has(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]))), 'Organic Shopping', ((has(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) OR has(['social', 'social-network', 'social-media', 'sm', 'social_network', 'social_media'], lower(d_med)) OR d_click = 'fbclid'), 'Organic Social', ((has(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) OR match(lower(d_med), 'video')), 'Organic Video', (has(['chatgpt.com', 'chat.openai.com', 'perplexity.ai', 'gemini.google.com', 'claude.ai', 'copilot.microsoft.com', 'deepseek.com', 'meta.ai', 'grok.com', 'you.com', 'phind.com'], replaceRegexpOne(lower(d_ref), '^www[.]', '')) OR has(['chatgpt.com', 'chat.openai.com', 'perplexity.ai', 'gemini.google.com', 'claude.ai', 'copilot.microsoft.com', 'deepseek.com', 'meta.ai', 'grok.com', 'you.com', 'phind.com'], replaceRegexpOne(lower(d_src), '^www[.]', '')) OR has(['chatgpt', 'openai', 'perplexity', 'claude', 'gemini', 'copilot', 'deepseek', 'grok', 'phind'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])), 'AI Assistant', ((has(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) OR lower(d_med) = 'organic'), 'Organic Search', ((has(['email', 'e-mail', 'mail', 'newsletter', 'gmail', 'outlook'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['email', 'e-mail', 'mail', 'newsletter', 'gmail', 'outlook'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) OR has(['email', 'e-mail', 'e_mail', 'newsletter'], lower(d_med))), 'Email', (lower(d_med) = 'affiliate'), 'Affiliate', (lower(d_src) = 'sms' OR lower(d_med) = 'sms'), 'SMS', (endsWith(lower(d_med), 'push') OR match(lower(d_med), 'mobile|notification')), 'Push', (d_ref != '' OR has(['referral', 'app', 'link'], lower(d_med))), 'Referral', 'Unknown') AS d_chan,
         argMinMerge(device_type) AS d_dev, argMinMerge(browser) AS d_brw, argMinMerge(os) AS d_os,
         argMinMerge(screen) AS d_scr, argMinMerge(country_code) AS d_ctry,
         argMinMerge(region) AS d_reg, argMinMerge(city) AS d_city, argMinMerge(locale) AS d_lang,
         argMinMerge(host) AS d_host
  FROM ket.sessions
  WHERE env_id = {env:UUID}
    AND toDate(UUIDv7ToDateTime(session_id)) IN (SELECT toDate(UUIDv7ToDateTime(session_id)) FROM (SELECT session_id FROM ket.events WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < addDays(to_ts, 1) AND session_id != toUUID('00000000-0000-0000-0000-000000000000') AND event = '$pageview' AND (browser = {p2:String}) AND startsWith(pathname, {p3:String})))
    AND session_id IN (SELECT session_id FROM ket.events WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < addDays(to_ts, 1) AND session_id != toUUID('00000000-0000-0000-0000-000000000000') AND event = '$pageview' AND (browser = {p2:String}) AND startsWith(pathname, {p3:String}))
  GROUP BY session_id
  HAVING st >= from_ts AND st < to_ts AND pv > 0 AND bot = 0
)
) AS s

-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1775822400000
-- p0 = "Firefox"
-- p1 = "/docs"
-- p2 = "Firefox"
-- p3 = "/docs"
-- p4 = "signup"
-- p5 = "^/pricing/.*$"
-- tz = "Europe/Rome"
-- setting readonly = 2
-- setting max_execution_time = 30
-- setting max_memory_usage = 2000000000
-- setting max_bytes_before_external_group_by = 1000000000
-- setting max_bytes_before_external_sort = 1000000000
-- setting max_rows_to_read = 5000000000
-- setting max_result_rows = 50000
-- setting result_overflow_mode = "throw"
-- setting max_threads = 0
-- setting use_query_cache = 0
-- setting json_type_escape_dots_in_keys = 1
-- setting log_comment = "{\"op\":\"insights.query\",\"request_id\":null,\"env_id\":\"00000000-0000-0000-0000-0000000000e1\"}"

-- next statement
WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts,
     toDateTime64(toStartOfDay(subtractDays(toTimeZone(now_ts, {tz:String}), 14), {tz:String}), 3, 'UTC') AS from_cur,
     least(now_ts + toIntervalMillisecond(1), now_ts + toIntervalMillisecond(1)) AS to_cur,
     toDateTime64(toTimeZone(toDateTime(toStartOfInterval(fromUnixTimestamp64Milli(toUnixTimestamp64Milli(from_cur) - (toUnixTimestamp64Milli(to_cur) - toUnixTimestamp64Milli(from_cur)), 'UTC'), INTERVAL 1 HOUR, 'UTC')), {tz:String}), 3, 'UTC') AS from_ts,
     from_cur AS to_ts,
     toTimeZone(toDateTime(toStartOfInterval(from_ts, INTERVAL 1 HOUR, 'UTC')), {tz:String}) AS from_fill,
     toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill
SELECT toUnixTimestamp(b) AS ts, formatDateTime(b, '%Y-%m-%dT%H:%i:%S%z', {tz:String}) AS bucket, pvs, vis, ses
FROM (
  SELECT b, sum(pvs) AS pvs, sum(vis) AS vis, sum(ses) AS ses FROM (
    SELECT toDateTime(toTimeZone(toDateTime(toStartOfInterval(ts, INTERVAL 1 HOUR, 'UTC')), {tz:String}), {tz:String}) AS b, toUInt64(count()) AS pvs, toUInt64(uniq(ket_canon(user_id))) AS vis, toUInt64(0) AS ses
    FROM ket.events WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < to_ts AND event = '$pageview' AND is_bot = 0 AND (browser = {p0:String}) AND startsWith(pathname, {p1:String}) GROUP BY b
    UNION ALL
    SELECT toDateTime(toTimeZone(toDateTime(toStartOfInterval(st, INTERVAL 1 HOUR, 'UTC')), {tz:String}), {tz:String}) AS b, toUInt64(0) AS pvs, toUInt64(0) AS vis, toUInt64(count()) AS ses
    FROM (SELECT ket_canon(any(user_id)) AS u, min(start_ts) AS st, max(end_ts) AS et,
         sum(pageview_count) AS pv, sum(screen_count) AS sc, max(is_bot) AS bot,
         toUnixTimestamp64Milli(et) - toUnixTimestamp64Milli(st) AS dur_ms,
         pv + sc <= 1 AND dur_ms < 10000 AS bounce, session_id IN (SELECT session_id FROM ket.events WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < addDays(to_ts, 1) AND session_id != toUUID('00000000-0000-0000-0000-000000000000') AND ((event = {p4:String}) OR (event = '$pageview' AND match(pathname, {p5:String}))) AND (browser = {p2:String}) AND startsWith(pathname, {p3:String})) AS conv,
         argMinMerge(entry_page) AS ep, argMaxMerge(exit_page) AS xp,
         if(ep = '', argMinMerge(entry_pathname), ep) AS d_entry,
         if(xp = '', path(argMaxMerge(exit_url)), xp) AS d_exit,
         argMinMerge(referring_domain) AS d_ref, argMinMerge(utm_source) AS d_src,
         argMinMerge(utm_medium) AS d_med, argMinMerge(utm_campaign) AS d_cmp,
         argMinMerge(utm_content) AS d_cnt, argMinMerge(utm_term) AS d_trm,
         argMinMerge(click_id) AS d_click, multiIf((d_ref = '' AND d_src = '' AND d_med = '' AND d_click = ''), 'Direct', ((has(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) AND match(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')), 'Paid Shopping', (has(['gclid', 'gbraid', 'wbraid', 'msclkid'], d_click) OR ((has(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) AND match(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$'))), 'Paid Search', (has(['ttclid', 'li_fat_id', 'twclid'], d_click) OR ((has(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) AND match(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$'))), 'Paid Social', ((has(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) AND match(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')), 'Paid Video', (has(['display', 'banner', 'expandable', 'interstitial', 'cpm'], lower(d_med))), 'Display', (match(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')), 'Paid Other', ((has(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]))), 'Organic Shopping', ((has(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) OR has(['social', 'social-network', 'social-media', 'sm', 'social_network', 'social_media'], lower(d_med)) OR d_click = 'fbclid'), 'Organic Social', ((has(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) OR match(lower(d_med), 'video')), 'Organic Video', (has(['chatgpt.com', 'chat.openai.com', 'perplexity.ai', 'gemini.google.com', 'claude.ai', 'copilot.microsoft.com', 'deepseek.com', 'meta.ai', 'grok.com', 'you.com', 'phind.com'], replaceRegexpOne(lower(d_ref), '^www[.]', '')) OR has(['chatgpt.com', 'chat.openai.com', 'perplexity.ai', 'gemini.google.com', 'claude.ai', 'copilot.microsoft.com', 'deepseek.com', 'meta.ai', 'grok.com', 'you.com', 'phind.com'], replaceRegexpOne(lower(d_src), '^www[.]', '')) OR has(['chatgpt', 'openai', 'perplexity', 'claude', 'gemini', 'copilot', 'deepseek', 'grok', 'phind'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])), 'AI Assistant', ((has(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) OR lower(d_med) = 'organic'), 'Organic Search', ((has(['email', 'e-mail', 'mail', 'newsletter', 'gmail', 'outlook'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['email', 'e-mail', 'mail', 'newsletter', 'gmail', 'outlook'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) OR has(['email', 'e-mail', 'e_mail', 'newsletter'], lower(d_med))), 'Email', (lower(d_med) = 'affiliate'), 'Affiliate', (lower(d_src) = 'sms' OR lower(d_med) = 'sms'), 'SMS', (endsWith(lower(d_med), 'push') OR match(lower(d_med), 'mobile|notification')), 'Push', (d_ref != '' OR has(['referral', 'app', 'link'], lower(d_med))), 'Referral', 'Unknown') AS d_chan,
         argMinMerge(device_type) AS d_dev, argMinMerge(browser) AS d_brw, argMinMerge(os) AS d_os,
         argMinMerge(screen) AS d_scr, argMinMerge(country_code) AS d_ctry,
         argMinMerge(region) AS d_reg, argMinMerge(city) AS d_city, argMinMerge(locale) AS d_lang,
         argMinMerge(host) AS d_host
  FROM ket.sessions
  WHERE env_id = {env:UUID}
    AND toDate(UUIDv7ToDateTime(session_id)) IN (SELECT toDate(UUIDv7ToDateTime(session_id)) FROM (SELECT session_id FROM ket.events WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < addDays(to_ts, 1) AND session_id != toUUID('00000000-0000-0000-0000-000000000000') AND event = '$pageview' AND (browser = {p2:String}) AND startsWith(pathname, {p3:String})))
    AND session_id IN (SELECT session_id FROM ket.events WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < addDays(to_ts, 1) AND session_id != toUUID('00000000-0000-0000-0000-000000000000') AND event = '$pageview' AND (browser = {p2:String}) AND startsWith(pathname, {p3:String}))
  GROUP BY session_id
  HAVING st >= from_ts AND st < to_ts AND pv > 0 AND bot = 0
) GROUP BY b
  )
  GROUP BY b
  ORDER BY b WITH FILL FROM from_fill TO to_fill STEP INTERVAL 1 HOUR
)

-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1775822400000
-- p0 = "Firefox"
-- p1 = "/docs"
-- p2 = "Firefox"
-- p3 = "/docs"
-- p4 = "signup"
-- p5 = "^/pricing/.*$"
-- tz = "Europe/Rome"
-- setting readonly = 2
-- setting max_execution_time = 30
-- setting max_memory_usage = 2000000000
-- setting max_bytes_before_external_group_by = 1000000000
-- setting max_bytes_before_external_sort = 1000000000
-- setting max_rows_to_read = 5000000000
-- setting max_result_rows = 50000
-- setting result_overflow_mode = "throw"
-- setting max_threads = 0
-- setting use_query_cache = 0
-- setting json_type_escape_dots_in_keys = 1
-- setting log_comment = "{\"op\":\"insights.query\",\"request_id\":null,\"env_id\":\"00000000-0000-0000-0000-0000000000e1\"}"

-- next statement
WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts,
     toDateTime64(toStartOfDay(subtractDays(toTimeZone(now_ts, {tz:String}), 14), {tz:String}), 3, 'UTC') AS from_cur,
     least(now_ts + toIntervalMillisecond(1), now_ts + toIntervalMillisecond(1)) AS to_cur,
     toDateTime64(toTimeZone(toDateTime(toStartOfInterval(fromUnixTimestamp64Milli(toUnixTimestamp64Milli(from_cur) - (toUnixTimestamp64Milli(to_cur) - toUnixTimestamp64Milli(from_cur)), 'UTC'), INTERVAL 1 HOUR, 'UTC')), {tz:String}), 3, 'UTC') AS from_ts,
     from_cur AS to_ts,
     toTimeZone(toDateTime(toStartOfInterval(from_ts, INTERVAL 1 HOUR, 'UTC')), {tz:String}) AS from_fill,
     toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill
SELECT pathname AS value, uniq(ket_canon(user_id)) AS vis, count() AS pvs
FROM ket.events WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < to_ts AND event = '$pageview' AND is_bot = 0 AND (browser = {p0:String}) AND startsWith(pathname, {p1:String})
GROUP BY value ORDER BY vis DESC, pvs DESC, value LIMIT 10

-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1775822400000
-- p0 = "Firefox"
-- p1 = "/docs"
-- tz = "Europe/Rome"
-- setting readonly = 2
-- setting max_execution_time = 30
-- setting max_memory_usage = 2000000000
-- setting max_bytes_before_external_group_by = 1000000000
-- setting max_bytes_before_external_sort = 1000000000
-- setting max_rows_to_read = 5000000000
-- setting max_result_rows = 50000
-- setting result_overflow_mode = "throw"
-- setting max_threads = 0
-- setting use_query_cache = 0
-- setting json_type_escape_dots_in_keys = 1
-- setting log_comment = "{\"op\":\"insights.query\",\"request_id\":null,\"env_id\":\"00000000-0000-0000-0000-0000000000e1\"}"

-- next statement
WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts,
     toDateTime64(toStartOfDay(subtractDays(toTimeZone(now_ts, {tz:String}), 14), {tz:String}), 3, 'UTC') AS from_cur,
     least(now_ts + toIntervalMillisecond(1), now_ts + toIntervalMillisecond(1)) AS to_cur,
     toDateTime64(toTimeZone(toDateTime(toStartOfInterval(fromUnixTimestamp64Milli(toUnixTimestamp64Milli(from_cur) - (toUnixTimestamp64Milli(to_cur) - toUnixTimestamp64Milli(from_cur)), 'UTC'), INTERVAL 1 HOUR, 'UTC')), {tz:String}), 3, 'UTC') AS from_ts,
     from_cur AS to_ts,
     toTimeZone(toDateTime(toStartOfInterval(from_ts, INTERVAL 1 HOUR, 'UTC')), {tz:String}) AS from_fill,
     toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill
SELECT d.1 AS dim, d.2 AS value, uniq(u) AS vis, count() AS ses, countIf(bounce) AS bounces,
       countIf(conv) AS convs
FROM (SELECT ket_canon(any(user_id)) AS u, min(start_ts) AS st, max(end_ts) AS et,
         sum(pageview_count) AS pv, sum(screen_count) AS sc, max(is_bot) AS bot,
         toUnixTimestamp64Milli(et) - toUnixTimestamp64Milli(st) AS dur_ms,
         pv + sc <= 1 AND dur_ms < 10000 AS bounce, session_id IN (SELECT session_id FROM ket.events WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < addDays(to_ts, 1) AND session_id != toUUID('00000000-0000-0000-0000-000000000000') AND ((event = {p2:String}) OR (event = '$pageview' AND match(pathname, {p3:String}))) AND (browser = {p0:String}) AND startsWith(pathname, {p1:String})) AS conv,
         argMinMerge(entry_page) AS ep, argMaxMerge(exit_page) AS xp,
         if(ep = '', argMinMerge(entry_pathname), ep) AS d_entry,
         if(xp = '', path(argMaxMerge(exit_url)), xp) AS d_exit,
         argMinMerge(referring_domain) AS d_ref, argMinMerge(utm_source) AS d_src,
         argMinMerge(utm_medium) AS d_med, argMinMerge(utm_campaign) AS d_cmp,
         argMinMerge(utm_content) AS d_cnt, argMinMerge(utm_term) AS d_trm,
         argMinMerge(click_id) AS d_click, multiIf((d_ref = '' AND d_src = '' AND d_med = '' AND d_click = ''), 'Direct', ((has(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) AND match(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')), 'Paid Shopping', (has(['gclid', 'gbraid', 'wbraid', 'msclkid'], d_click) OR ((has(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) AND match(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$'))), 'Paid Search', (has(['ttclid', 'li_fat_id', 'twclid'], d_click) OR ((has(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) AND match(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$'))), 'Paid Social', ((has(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) AND match(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')), 'Paid Video', (has(['display', 'banner', 'expandable', 'interstitial', 'cpm'], lower(d_med))), 'Display', (match(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')), 'Paid Other', ((has(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]))), 'Organic Shopping', ((has(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) OR has(['social', 'social-network', 'social-media', 'sm', 'social_network', 'social_media'], lower(d_med)) OR d_click = 'fbclid'), 'Organic Social', ((has(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) OR match(lower(d_med), 'video')), 'Organic Video', (has(['chatgpt.com', 'chat.openai.com', 'perplexity.ai', 'gemini.google.com', 'claude.ai', 'copilot.microsoft.com', 'deepseek.com', 'meta.ai', 'grok.com', 'you.com', 'phind.com'], replaceRegexpOne(lower(d_ref), '^www[.]', '')) OR has(['chatgpt.com', 'chat.openai.com', 'perplexity.ai', 'gemini.google.com', 'claude.ai', 'copilot.microsoft.com', 'deepseek.com', 'meta.ai', 'grok.com', 'you.com', 'phind.com'], replaceRegexpOne(lower(d_src), '^www[.]', '')) OR has(['chatgpt', 'openai', 'perplexity', 'claude', 'gemini', 'copilot', 'deepseek', 'grok', 'phind'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])), 'AI Assistant', ((has(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) OR lower(d_med) = 'organic'), 'Organic Search', ((has(['email', 'e-mail', 'mail', 'newsletter', 'gmail', 'outlook'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['email', 'e-mail', 'mail', 'newsletter', 'gmail', 'outlook'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) OR has(['email', 'e-mail', 'e_mail', 'newsletter'], lower(d_med))), 'Email', (lower(d_med) = 'affiliate'), 'Affiliate', (lower(d_src) = 'sms' OR lower(d_med) = 'sms'), 'SMS', (endsWith(lower(d_med), 'push') OR match(lower(d_med), 'mobile|notification')), 'Push', (d_ref != '' OR has(['referral', 'app', 'link'], lower(d_med))), 'Referral', 'Unknown') AS d_chan,
         argMinMerge(device_type) AS d_dev, argMinMerge(browser) AS d_brw, argMinMerge(os) AS d_os,
         argMinMerge(screen) AS d_scr, argMinMerge(country_code) AS d_ctry,
         argMinMerge(region) AS d_reg, argMinMerge(city) AS d_city, argMinMerge(locale) AS d_lang,
         argMinMerge(host) AS d_host
  FROM ket.sessions
  WHERE env_id = {env:UUID}
    AND toDate(UUIDv7ToDateTime(session_id)) IN (SELECT toDate(UUIDv7ToDateTime(session_id)) FROM (SELECT session_id FROM ket.events WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < addDays(to_ts, 1) AND session_id != toUUID('00000000-0000-0000-0000-000000000000') AND event = '$pageview' AND (browser = {p0:String}) AND startsWith(pathname, {p1:String})))
    AND session_id IN (SELECT session_id FROM ket.events WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < addDays(to_ts, 1) AND session_id != toUUID('00000000-0000-0000-0000-000000000000') AND event = '$pageview' AND (browser = {p0:String}) AND startsWith(pathname, {p1:String}))
  GROUP BY session_id
  HAVING st >= from_ts AND st < to_ts AND pv > 0 AND bot = 0
)
ARRAY JOIN [('entry_pages', toString(d_entry)), ('exit_pages', toString(d_exit)), ('referrers', toString(d_ref)), ('channel_types', toString(d_chan)), ('utm_sources', toString(d_src)), ('utm_mediums', toString(d_med)), ('utm_campaigns', toString(d_cmp)), ('utm_contents', toString(d_cnt)), ('utm_terms', toString(d_trm)), ('device_types', toString(d_dev)), ('browsers', toString(d_brw)), ('os', toString(d_os)), ('screen_sizes', toString(d_scr)), ('countries', toString(d_ctry)), ('regions', toString(concat(d_ctry, '\t', d_reg))), ('cities', toString(concat(d_ctry, '\t', d_city))), ('languages', toString(d_lang)), ('hostnames', toString(d_host))] AS d
GROUP BY dim, value
ORDER BY dim, vis DESC, ses DESC, value
LIMIT 10 BY dim

-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1775822400000
-- p0 = "Firefox"
-- p1 = "/docs"
-- p2 = "signup"
-- p3 = "^/pricing/.*$"
-- tz = "Europe/Rome"
-- setting readonly = 2
-- setting max_execution_time = 30
-- setting max_memory_usage = 2000000000
-- setting max_bytes_before_external_group_by = 1000000000
-- setting max_bytes_before_external_sort = 1000000000
-- setting max_rows_to_read = 5000000000
-- setting max_result_rows = 50000
-- setting result_overflow_mode = "throw"
-- setting max_threads = 0
-- setting use_query_cache = 0
-- setting json_type_escape_dots_in_keys = 1
-- setting log_comment = "{\"op\":\"insights.query\",\"request_id\":null,\"env_id\":\"00000000-0000-0000-0000-0000000000e1\"}"

-- next statement
WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts,
     toDateTime64(toStartOfDay(subtractDays(toTimeZone(now_ts, {tz:String}), 14), {tz:String}), 3, 'UTC') AS from_cur,
     least(now_ts + toIntervalMillisecond(1), now_ts + toIntervalMillisecond(1)) AS to_cur,
     toDateTime64(toTimeZone(toDateTime(toStartOfInterval(fromUnixTimestamp64Milli(toUnixTimestamp64Milli(from_cur) - (toUnixTimestamp64Milli(to_cur) - toUnixTimestamp64Milli(from_cur)), 'UTC'), INTERVAL 1 HOUR, 'UTC')), {tz:String}), 3, 'UTC') AS from_ts,
     from_cur AS to_ts,
     toTimeZone(toDateTime(toStartOfInterval(from_ts, INTERVAL 1 HOUR, 'UTC')), {tz:String}) AS from_fill,
     toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill
SELECT * FROM (
  SELECT 1 AS overall, '' AS value, count() AS n, quantilesIf(0.5, 0.75, 0.9, 0.99)(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$lcp`)), NULL), 0), isNotNull(ifNotFinite(toFloat64OrNull(toString(properties.`$lcp`)), NULL))), count(ifNotFinite(toFloat64OrNull(toString(properties.`$lcp`)), NULL)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$lcp`)), NULL) <= 2500, 0)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$lcp`)), NULL) > 4000, 0)),
       quantilesIf(0.5, 0.75, 0.9, 0.99)(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$inp`)), NULL), 0), isNotNull(ifNotFinite(toFloat64OrNull(toString(properties.`$inp`)), NULL))), count(ifNotFinite(toFloat64OrNull(toString(properties.`$inp`)), NULL)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$inp`)), NULL) <= 200, 0)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$inp`)), NULL) > 500, 0)),
       quantilesIf(0.5, 0.75, 0.9, 0.99)(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$cls`)), NULL), 0), isNotNull(ifNotFinite(toFloat64OrNull(toString(properties.`$cls`)), NULL))), count(ifNotFinite(toFloat64OrNull(toString(properties.`$cls`)), NULL)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$cls`)), NULL) <= 0.1, 0)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$cls`)), NULL) > 0.25, 0)),
       quantilesIf(0.5, 0.75, 0.9, 0.99)(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$fcp`)), NULL), 0), isNotNull(ifNotFinite(toFloat64OrNull(toString(properties.`$fcp`)), NULL))), count(ifNotFinite(toFloat64OrNull(toString(properties.`$fcp`)), NULL)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$fcp`)), NULL) <= 1800, 0)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$fcp`)), NULL) > 3000, 0)),
       quantilesIf(0.5, 0.75, 0.9, 0.99)(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$ttfb`)), NULL), 0), isNotNull(ifNotFinite(toFloat64OrNull(toString(properties.`$ttfb`)), NULL))), count(ifNotFinite(toFloat64OrNull(toString(properties.`$ttfb`)), NULL)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$ttfb`)), NULL) <= 800, 0)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$ttfb`)), NULL) > 1800, 0))
  FROM ket.events WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < to_ts AND event = '$web_vitals' AND is_bot = 0 AND (browser = {p0:String}) AND startsWith(pathname, {p1:String})
  UNION ALL
  SELECT * FROM (
    SELECT 0 AS overall, pathname AS value, count() AS n, quantilesIf(0.5, 0.75, 0.9, 0.99)(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$lcp`)), NULL), 0), isNotNull(ifNotFinite(toFloat64OrNull(toString(properties.`$lcp`)), NULL))), count(ifNotFinite(toFloat64OrNull(toString(properties.`$lcp`)), NULL)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$lcp`)), NULL) <= 2500, 0)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$lcp`)), NULL) > 4000, 0)),
       quantilesIf(0.5, 0.75, 0.9, 0.99)(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$inp`)), NULL), 0), isNotNull(ifNotFinite(toFloat64OrNull(toString(properties.`$inp`)), NULL))), count(ifNotFinite(toFloat64OrNull(toString(properties.`$inp`)), NULL)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$inp`)), NULL) <= 200, 0)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$inp`)), NULL) > 500, 0)),
       quantilesIf(0.5, 0.75, 0.9, 0.99)(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$cls`)), NULL), 0), isNotNull(ifNotFinite(toFloat64OrNull(toString(properties.`$cls`)), NULL))), count(ifNotFinite(toFloat64OrNull(toString(properties.`$cls`)), NULL)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$cls`)), NULL) <= 0.1, 0)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$cls`)), NULL) > 0.25, 0)),
       quantilesIf(0.5, 0.75, 0.9, 0.99)(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$fcp`)), NULL), 0), isNotNull(ifNotFinite(toFloat64OrNull(toString(properties.`$fcp`)), NULL))), count(ifNotFinite(toFloat64OrNull(toString(properties.`$fcp`)), NULL)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$fcp`)), NULL) <= 1800, 0)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$fcp`)), NULL) > 3000, 0)),
       quantilesIf(0.5, 0.75, 0.9, 0.99)(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$ttfb`)), NULL), 0), isNotNull(ifNotFinite(toFloat64OrNull(toString(properties.`$ttfb`)), NULL))), count(ifNotFinite(toFloat64OrNull(toString(properties.`$ttfb`)), NULL)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$ttfb`)), NULL) <= 800, 0)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$ttfb`)), NULL) > 1800, 0))
    FROM ket.events WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < to_ts AND event = '$web_vitals' AND is_bot = 0 AND (browser = {p0:String}) AND startsWith(pathname, {p1:String})
    GROUP BY value ORDER BY n DESC, value LIMIT 10
  )
)
ORDER BY overall DESC, n DESC, value

-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1775822400000
-- p0 = "Firefox"
-- p1 = "/docs"
-- tz = "Europe/Rome"
-- setting readonly = 2
-- setting max_execution_time = 30
-- setting max_memory_usage = 2000000000
-- setting max_bytes_before_external_group_by = 1000000000
-- setting max_bytes_before_external_sort = 1000000000
-- setting max_rows_to_read = 5000000000
-- setting max_result_rows = 50000
-- setting result_overflow_mode = "throw"
-- setting max_threads = 0
-- setting use_query_cache = 0
-- setting json_type_escape_dots_in_keys = 1
-- setting log_comment = "{\"op\":\"insights.query\",\"request_id\":null,\"env_id\":\"00000000-0000-0000-0000-0000000000e1\"}"

-- next statement
WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts,
     toDateTime64(toStartOfDay(subtractDays(toTimeZone(now_ts, {tz:String}), 14), {tz:String}), 3, 'UTC') AS from_cur,
     least(now_ts + toIntervalMillisecond(1), now_ts + toIntervalMillisecond(1)) AS to_cur,
     toDateTime64(toTimeZone(toDateTime(toStartOfInterval(fromUnixTimestamp64Milli(toUnixTimestamp64Milli(from_cur) - (toUnixTimestamp64Milli(to_cur) - toUnixTimestamp64Milli(from_cur)), 'UTC'), INTERVAL 1 HOUR, 'UTC')), {tz:String}), 3, 'UTC') AS from_ts,
     from_cur AS to_ts,
     toTimeZone(toDateTime(toStartOfInterval(from_ts, INTERVAL 1 HOUR, 'UTC')), {tz:String}) AS from_fill,
     toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill
SELECT * FROM (
  SELECT 1 AS overall, '' AS value, count() AS n, avgOrNull(ifNotFinite(toFloat64OrNull(toString(properties.`$prev_pageview_max_scroll_pct`)), NULL)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$prev_pageview_max_scroll_pct`)), NULL) >= 75, 0)), count(ifNotFinite(toFloat64OrNull(toString(properties.`$prev_pageview_max_scroll_pct`)), NULL)), avgOrNull(ifNotFinite(toFloat64OrNull(toString(properties.`$prev_pageview_duration_ms`)), NULL)) / 1000
  FROM ket.events WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < to_ts AND event = '$pageleave' AND is_bot = 0 AND (browser = {p0:String}) AND startsWith(pathname, {p1:String})
  UNION ALL
  SELECT * FROM (
    SELECT 0 AS overall, pathname AS value, count() AS n, avgOrNull(ifNotFinite(toFloat64OrNull(toString(properties.`$prev_pageview_max_scroll_pct`)), NULL)), countIf(ifNull(ifNotFinite(toFloat64OrNull(toString(properties.`$prev_pageview_max_scroll_pct`)), NULL) >= 75, 0)), count(ifNotFinite(toFloat64OrNull(toString(properties.`$prev_pageview_max_scroll_pct`)), NULL)), avgOrNull(ifNotFinite(toFloat64OrNull(toString(properties.`$prev_pageview_duration_ms`)), NULL)) / 1000
    FROM ket.events WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < to_ts AND event = '$pageleave' AND is_bot = 0 AND (browser = {p0:String}) AND startsWith(pathname, {p1:String})
    GROUP BY value ORDER BY n DESC, value LIMIT 10
  )
)
ORDER BY overall DESC, n DESC, value

-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1775822400000
-- p0 = "Firefox"
-- p1 = "/docs"
-- tz = "Europe/Rome"
-- setting readonly = 2
-- setting max_execution_time = 30
-- setting max_memory_usage = 2000000000
-- setting max_bytes_before_external_group_by = 1000000000
-- setting max_bytes_before_external_sort = 1000000000
-- setting max_rows_to_read = 5000000000
-- setting max_result_rows = 50000
-- setting result_overflow_mode = "throw"
-- setting max_threads = 0
-- setting use_query_cache = 0
-- setting json_type_escape_dots_in_keys = 1
-- setting log_comment = "{\"op\":\"insights.query\",\"request_id\":null,\"env_id\":\"00000000-0000-0000-0000-0000000000e1\"}"

-- next statement
WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts,
     toDateTime64(toStartOfDay(subtractDays(toTimeZone(now_ts, {tz:String}), 14), {tz:String}), 3, 'UTC') AS from_cur,
     least(now_ts + toIntervalMillisecond(1), now_ts + toIntervalMillisecond(1)) AS to_cur,
     toDateTime64(toTimeZone(toDateTime(toStartOfInterval(fromUnixTimestamp64Milli(toUnixTimestamp64Milli(from_cur) - (toUnixTimestamp64Milli(to_cur) - toUnixTimestamp64Milli(from_cur)), 'UTC'), INTERVAL 1 HOUR, 'UTC')), {tz:String}), 3, 'UTC') AS from_ts,
     from_cur AS to_ts,
     toTimeZone(toDateTime(toStartOfInterval(from_ts, INTERVAL 1 HOUR, 'UTC')), {tz:String}) AS from_fill,
     toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill
SELECT extract(toString(properties.`$elements_chain`), 'href="(https?://[^"]+)"') AS value, uniq(ket_canon(user_id)) AS vis, count() AS clicks
FROM ket.events WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < to_ts AND event = '$autocapture' AND toString(properties.`$event_type`) = 'click' AND value != '' AND NOT has([domainWithoutWWW(url), replaceRegexpOne(toString(host), '^www[.]', ''), domainWithoutWWW(toString(properties.`$current_url`))], domainWithoutWWW(value)) AND is_bot = 0 AND (browser = {p0:String}) AND startsWith(pathname, {p1:String})
GROUP BY value ORDER BY vis DESC, clicks DESC, value LIMIT 10

-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1775822400000
-- p0 = "Firefox"
-- p1 = "/docs"
-- tz = "Europe/Rome"
-- setting readonly = 2
-- setting max_execution_time = 30
-- setting max_memory_usage = 2000000000
-- setting max_bytes_before_external_group_by = 1000000000
-- setting max_bytes_before_external_sort = 1000000000
-- setting max_rows_to_read = 5000000000
-- setting max_result_rows = 50000
-- setting result_overflow_mode = "throw"
-- setting max_threads = 0
-- setting use_query_cache = 0
-- setting json_type_escape_dots_in_keys = 1
-- setting log_comment = "{\"op\":\"insights.query\",\"request_id\":null,\"env_id\":\"00000000-0000-0000-0000-0000000000e1\"}"

-- next statement
WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts,
     toDateTime64(toStartOfDay(subtractDays(toTimeZone(now_ts, {tz:String}), 14), {tz:String}), 3, 'UTC') AS from_cur,
     least(now_ts + toIntervalMillisecond(1), now_ts + toIntervalMillisecond(1)) AS to_cur,
     toDateTime64(toTimeZone(toDateTime(toStartOfInterval(fromUnixTimestamp64Milli(toUnixTimestamp64Milli(from_cur) - (toUnixTimestamp64Milli(to_cur) - toUnixTimestamp64Milli(from_cur)), 'UTC'), INTERVAL 1 HOUR, 'UTC')), {tz:String}), 3, 'UTC') AS from_ts,
     from_cur AS to_ts,
     toTimeZone(toDateTime(toStartOfInterval(from_ts, INTERVAL 1 HOUR, 'UTC')), {tz:String}) AS from_fill,
     toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill
SELECT pathname AS value, uniq(ket_canon(user_id)) AS vis, count() AS pvs
FROM ket.events WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < to_ts AND event = '$pageview' AND match(toString(properties.`$title`), '(^|[^0-9])404([^0-9]|$)|(?i:not found)') AND is_bot = 0 AND (browser = {p0:String}) AND startsWith(pathname, {p1:String})
GROUP BY value ORDER BY vis DESC, pvs DESC, value LIMIT 10

-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1775822400000
-- p0 = "Firefox"
-- p1 = "/docs"
-- tz = "Europe/Rome"
-- setting readonly = 2
-- setting max_execution_time = 30
-- setting max_memory_usage = 2000000000
-- setting max_bytes_before_external_group_by = 1000000000
-- setting max_bytes_before_external_sort = 1000000000
-- setting max_rows_to_read = 5000000000
-- setting max_result_rows = 50000
-- setting result_overflow_mode = "throw"
-- setting max_threads = 0
-- setting use_query_cache = 0
-- setting json_type_escape_dots_in_keys = 1
-- setting log_comment = "{\"op\":\"insights.query\",\"request_id\":null,\"env_id\":\"00000000-0000-0000-0000-0000000000e1\"}"

-- next statement
WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts,
     toDateTime64(toStartOfDay(subtractDays(toTimeZone(now_ts, {tz:String}), 14), {tz:String}), 3, 'UTC') AS from_cur,
     least(now_ts + toIntervalMillisecond(1), now_ts + toIntervalMillisecond(1)) AS to_cur,
     toDateTime64(toTimeZone(toDateTime(toStartOfInterval(fromUnixTimestamp64Milli(toUnixTimestamp64Milli(from_cur) - (toUnixTimestamp64Milli(to_cur) - toUnixTimestamp64Milli(from_cur)), 'UTC'), INTERVAL 1 HOUR, 'UTC')), {tz:String}), 3, 'UTC') AS from_ts,
     from_cur AS to_ts,
     toTimeZone(toDateTime(toStartOfInterval(from_ts, INTERVAL 1 HOUR, 'UTC')), {tz:String}) AS from_fill,
     toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill
SELECT uniqIf(ket_canon(user_id), (event = {p0:String})), countIf((event = {p0:String})), uniqIf(ket_canon(user_id), (event = '$pageview' AND match(pathname, {p1:String}))), countIf((event = '$pageview' AND match(pathname, {p1:String}))) FROM ket.events WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < to_ts AND ((event = {p0:String}) OR (event = '$pageview' AND match(pathname, {p1:String}))) AND is_bot = 0 AND (browser = {p2:String}) AND startsWith(pathname, {p3:String})
-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1775822400000
-- p0 = "signup"
-- p1 = "^/pricing/.*$"
-- p2 = "Firefox"
-- p3 = "/docs"
-- tz = "Europe/Rome"
-- setting readonly = 2
-- setting max_execution_time = 30
-- setting max_memory_usage = 2000000000
-- setting max_bytes_before_external_group_by = 1000000000
-- setting max_bytes_before_external_sort = 1000000000
-- setting max_rows_to_read = 5000000000
-- setting max_result_rows = 50000
-- setting result_overflow_mode = "throw"
-- setting max_threads = 0
-- setting use_query_cache = 0
-- setting json_type_escape_dots_in_keys = 1
-- setting log_comment = "{\"op\":\"insights.query\",\"request_id\":null,\"env_id\":\"00000000-0000-0000-0000-0000000000e1\"}"
