-- no Doris equivalent: ket_canon
SELECT p.pvs, p.vis, s.ses, s.bounces, s.avg_dur
FROM (SELECT count(*) AS pvs, approx_count_distinct(ket_canon(user_id)) AS vis FROM ket.events WHERE env_id = {env:UUID} AND ts >= (cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))) AND ts < (least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) AND event = '$pageview' AND is_bot = 0 AND (browser = {p0:String}) AND starts_with(pathname, {p1:String})) AS p
CROSS JOIN (
  SELECT count(*) AS ses, coalesce(sum(CASE WHEN bounce THEN 1 ELSE 0 END), 0) AS bounces, avg(dur_ms) / 1000 AS avg_dur FROM (SELECT ket_canon(any_value(user_id)) AS u, min(start_ts) AS st, max(end_ts) AS et,
         sum(pageview_count) AS pv, sum(screen_count) AS sc, max(is_bot) AS bot,
         cast(unix_timestamp(et) * 1000 AS BIGINT) - cast(unix_timestamp(st) * 1000 AS BIGINT) AS dur_ms,
         pv + sc <= 1 AND dur_ms < 10000 AS bounce, session_id IN (SELECT session_id FROM ket.events WHERE env_id = {env:UUID} AND ts >= (cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))) AND ts < days_add((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)), 1) AND session_id != '00000000-0000-0000-0000-000000000000' AND ((event = {p4:String}) OR (event = '$pageview' AND regexp(pathname, {p5:String}))) AND (browser = {p2:String}) AND starts_with(pathname, {p3:String})) AS conv,
         min_by_merge(entry_page) AS ep, max_by_merge(exit_page) AS xp,
         if(ep = '', min_by_merge(entry_pathname), ep) AS d_entry,
         if(xp = '', parse_url(max_by_merge(exit_url), 'PATH'), xp) AS d_exit,
         min_by_merge(referring_domain) AS d_ref, min_by_merge(utm_source) AS d_src,
         min_by_merge(utm_medium) AS d_med, min_by_merge(utm_campaign) AS d_cmp,
         min_by_merge(utm_content) AS d_cnt, min_by_merge(utm_term) AS d_trm,
         min_by_merge(click_id) AS d_click, CASE WHEN (d_ref = '' AND d_src = '' AND d_med = '' AND d_click = '') THEN 'Direct' WHEN ((array_contains(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) AND regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')) THEN 'Paid Shopping' WHEN (array_contains(['gclid', 'gbraid', 'wbraid', 'msclkid'], d_click) OR ((array_contains(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) AND regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$'))) THEN 'Paid Search' WHEN (array_contains(['ttclid', 'li_fat_id', 'twclid'], d_click) OR ((array_contains(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) AND regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$'))) THEN 'Paid Social' WHEN ((array_contains(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) AND regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')) THEN 'Paid Video' WHEN (array_contains(['display', 'banner', 'expandable', 'interstitial', 'cpm'], lower(d_med))) THEN 'Display' WHEN (regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')) THEN 'Paid Other' WHEN ((array_contains(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]))) THEN 'Organic Shopping' WHEN ((array_contains(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) OR array_contains(['social', 'social-network', 'social-media', 'sm', 'social_network', 'social_media'], lower(d_med)) OR d_click = 'fbclid') THEN 'Organic Social' WHEN ((array_contains(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) OR regexp(lower(d_med), 'video')) THEN 'Organic Video' WHEN (array_contains(['chatgpt.com', 'chat.openai.com', 'perplexity.ai', 'gemini.google.com', 'claude.ai', 'copilot.microsoft.com', 'deepseek.com', 'meta.ai', 'grok.com', 'you.com', 'phind.com'], regexp_replace_one(lower(d_ref), '^www[.]', '')) OR array_contains(['chatgpt.com', 'chat.openai.com', 'perplexity.ai', 'gemini.google.com', 'claude.ai', 'copilot.microsoft.com', 'deepseek.com', 'meta.ai', 'grok.com', 'you.com', 'phind.com'], regexp_replace_one(lower(d_src), '^www[.]', '')) OR array_contains(['chatgpt', 'openai', 'perplexity', 'claude', 'gemini', 'copilot', 'deepseek', 'grok', 'phind'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) THEN 'AI Assistant' WHEN ((array_contains(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) OR lower(d_med) = 'organic') THEN 'Organic Search' WHEN ((array_contains(['email', 'e-mail', 'mail', 'newsletter', 'gmail', 'outlook'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['email', 'e-mail', 'mail', 'newsletter', 'gmail', 'outlook'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) OR array_contains(['email', 'e-mail', 'e_mail', 'newsletter'], lower(d_med))) THEN 'Email' WHEN (lower(d_med) = 'affiliate') THEN 'Affiliate' WHEN (lower(d_src) = 'sms' OR lower(d_med) = 'sms') THEN 'SMS' WHEN (ends_with(lower(d_med), 'push') OR regexp(lower(d_med), 'mobile|notification')) THEN 'Push' WHEN (d_ref != '' OR array_contains(['referral', 'app', 'link'], lower(d_med))) THEN 'Referral' ELSE 'Unknown' END AS d_chan,
         min_by_merge(device_type) AS d_dev, min_by_merge(browser) AS d_brw, min_by_merge(os) AS d_os,
         min_by_merge(screen) AS d_scr, min_by_merge(country_code) AS d_ctry,
         min_by_merge(region) AS d_reg, min_by_merge(city) AS d_city, min_by_merge(locale) AS d_lang,
         min_by_merge(host) AS d_host
  FROM ket.sessions
  WHERE env_id = {env:UUID}
    AND to_date(from_millisecond(cast(conv(substr(replace(session_id, '-', ''), 1, 12), 16, 10) AS BIGINT))) IN (SELECT to_date(from_millisecond(cast(conv(substr(replace(session_id, '-', ''), 1, 12), 16, 10) AS BIGINT))) FROM (SELECT session_id FROM ket.events WHERE env_id = {env:UUID} AND ts >= (cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))) AND ts < days_add((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)), 1) AND session_id != '00000000-0000-0000-0000-000000000000' AND event = '$pageview' AND (browser = {p2:String}) AND starts_with(pathname, {p3:String})) AS _ket_d1)
    AND session_id IN (SELECT session_id FROM ket.events WHERE env_id = {env:UUID} AND ts >= (cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))) AND ts < days_add((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)), 1) AND session_id != '00000000-0000-0000-0000-000000000000' AND event = '$pageview' AND (browser = {p2:String}) AND starts_with(pathname, {p3:String}))
  GROUP BY session_id
  HAVING st >= (cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))) AND st < (least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) AND pv > 0 AND bot = 0
) AS _ket_d2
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
-- no Doris equivalent: ket_canon
SELECT cast(unix_timestamp(b) AS BIGINT) AS ts, concat(date_format(convert_tz(b, 'UTC', {tz:String}), '%Y-%m-%dT%H:%i:%S'), concat(if(timestampdiff(MINUTE, b, convert_tz(b, 'UTC', {tz:String})) < 0, '-', '+'), lpad(cast(abs(timestampdiff(MINUTE, b, convert_tz(b, 'UTC', {tz:String}))) DIV 60 AS STRING), 2, '0'), lpad(cast(abs(timestampdiff(MINUTE, b, convert_tz(b, 'UTC', {tz:String}))) % 60 AS STRING), 2, '0'))) AS bucket, pvs, vis, ses
FROM (
  SELECT g.b AS b, ifnull(f.pvs, 0) AS pvs, ifnull(f.vis, 0) AS vis, ifnull(f.ses, 0) AS ses
  FROM (SELECT b FROM (SELECT hours_add((date_trunc((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))), 'hour')), _ket_i) AS b FROM (SELECT 1) AS _ket_one LATERAL VIEW explode(array_range(0, timestampdiff(HOUR, (date_trunc((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))), 'hour')), (cast((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) + INTERVAL 999 MILLISECOND AS DATETIME))) + 1)) _ket_g AS _ket_i) AS _ket_gr WHERE b < (cast((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) + INTERVAL 999 MILLISECOND AS DATETIME))) AS g
  LEFT JOIN (
  SELECT b, sum(pvs) AS pvs, sum(vis) AS vis, sum(ses) AS ses FROM (
    SELECT cast(date_trunc(ts, 'hour') AS DATETIME) AS b, cast(count(*) AS BIGINT) AS pvs, cast(approx_count_distinct(ket_canon(user_id)) AS BIGINT) AS vis, cast(0 AS BIGINT) AS ses
    FROM ket.events WHERE env_id = {env:UUID} AND ts >= (cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))) AND ts < (least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) AND event = '$pageview' AND is_bot = 0 AND (browser = {p0:String}) AND starts_with(pathname, {p1:String}) GROUP BY b
    UNION ALL
    SELECT cast(date_trunc(st, 'hour') AS DATETIME) AS b, cast(0 AS BIGINT) AS pvs, cast(0 AS BIGINT) AS vis, cast(count(*) AS BIGINT) AS ses
    FROM (SELECT ket_canon(any_value(user_id)) AS u, min(start_ts) AS st, max(end_ts) AS et,
         sum(pageview_count) AS pv, sum(screen_count) AS sc, max(is_bot) AS bot,
         cast(unix_timestamp(et) * 1000 AS BIGINT) - cast(unix_timestamp(st) * 1000 AS BIGINT) AS dur_ms,
         pv + sc <= 1 AND dur_ms < 10000 AS bounce, session_id IN (SELECT session_id FROM ket.events WHERE env_id = {env:UUID} AND ts >= (cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))) AND ts < days_add((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)), 1) AND session_id != '00000000-0000-0000-0000-000000000000' AND ((event = {p4:String}) OR (event = '$pageview' AND regexp(pathname, {p5:String}))) AND (browser = {p2:String}) AND starts_with(pathname, {p3:String})) AS conv,
         min_by_merge(entry_page) AS ep, max_by_merge(exit_page) AS xp,
         if(ep = '', min_by_merge(entry_pathname), ep) AS d_entry,
         if(xp = '', parse_url(max_by_merge(exit_url), 'PATH'), xp) AS d_exit,
         min_by_merge(referring_domain) AS d_ref, min_by_merge(utm_source) AS d_src,
         min_by_merge(utm_medium) AS d_med, min_by_merge(utm_campaign) AS d_cmp,
         min_by_merge(utm_content) AS d_cnt, min_by_merge(utm_term) AS d_trm,
         min_by_merge(click_id) AS d_click, CASE WHEN (d_ref = '' AND d_src = '' AND d_med = '' AND d_click = '') THEN 'Direct' WHEN ((array_contains(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) AND regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')) THEN 'Paid Shopping' WHEN (array_contains(['gclid', 'gbraid', 'wbraid', 'msclkid'], d_click) OR ((array_contains(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) AND regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$'))) THEN 'Paid Search' WHEN (array_contains(['ttclid', 'li_fat_id', 'twclid'], d_click) OR ((array_contains(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) AND regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$'))) THEN 'Paid Social' WHEN ((array_contains(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) AND regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')) THEN 'Paid Video' WHEN (array_contains(['display', 'banner', 'expandable', 'interstitial', 'cpm'], lower(d_med))) THEN 'Display' WHEN (regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')) THEN 'Paid Other' WHEN ((array_contains(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]))) THEN 'Organic Shopping' WHEN ((array_contains(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) OR array_contains(['social', 'social-network', 'social-media', 'sm', 'social_network', 'social_media'], lower(d_med)) OR d_click = 'fbclid') THEN 'Organic Social' WHEN ((array_contains(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) OR regexp(lower(d_med), 'video')) THEN 'Organic Video' WHEN (array_contains(['chatgpt.com', 'chat.openai.com', 'perplexity.ai', 'gemini.google.com', 'claude.ai', 'copilot.microsoft.com', 'deepseek.com', 'meta.ai', 'grok.com', 'you.com', 'phind.com'], regexp_replace_one(lower(d_ref), '^www[.]', '')) OR array_contains(['chatgpt.com', 'chat.openai.com', 'perplexity.ai', 'gemini.google.com', 'claude.ai', 'copilot.microsoft.com', 'deepseek.com', 'meta.ai', 'grok.com', 'you.com', 'phind.com'], regexp_replace_one(lower(d_src), '^www[.]', '')) OR array_contains(['chatgpt', 'openai', 'perplexity', 'claude', 'gemini', 'copilot', 'deepseek', 'grok', 'phind'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) THEN 'AI Assistant' WHEN ((array_contains(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) OR lower(d_med) = 'organic') THEN 'Organic Search' WHEN ((array_contains(['email', 'e-mail', 'mail', 'newsletter', 'gmail', 'outlook'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['email', 'e-mail', 'mail', 'newsletter', 'gmail', 'outlook'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) OR array_contains(['email', 'e-mail', 'e_mail', 'newsletter'], lower(d_med))) THEN 'Email' WHEN (lower(d_med) = 'affiliate') THEN 'Affiliate' WHEN (lower(d_src) = 'sms' OR lower(d_med) = 'sms') THEN 'SMS' WHEN (ends_with(lower(d_med), 'push') OR regexp(lower(d_med), 'mobile|notification')) THEN 'Push' WHEN (d_ref != '' OR array_contains(['referral', 'app', 'link'], lower(d_med))) THEN 'Referral' ELSE 'Unknown' END AS d_chan,
         min_by_merge(device_type) AS d_dev, min_by_merge(browser) AS d_brw, min_by_merge(os) AS d_os,
         min_by_merge(screen) AS d_scr, min_by_merge(country_code) AS d_ctry,
         min_by_merge(region) AS d_reg, min_by_merge(city) AS d_city, min_by_merge(locale) AS d_lang,
         min_by_merge(host) AS d_host
  FROM ket.sessions
  WHERE env_id = {env:UUID}
    AND to_date(from_millisecond(cast(conv(substr(replace(session_id, '-', ''), 1, 12), 16, 10) AS BIGINT))) IN (SELECT to_date(from_millisecond(cast(conv(substr(replace(session_id, '-', ''), 1, 12), 16, 10) AS BIGINT))) FROM (SELECT session_id FROM ket.events WHERE env_id = {env:UUID} AND ts >= (cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))) AND ts < days_add((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)), 1) AND session_id != '00000000-0000-0000-0000-000000000000' AND event = '$pageview' AND (browser = {p2:String}) AND starts_with(pathname, {p3:String})) AS _ket_d1)
    AND session_id IN (SELECT session_id FROM ket.events WHERE env_id = {env:UUID} AND ts >= (cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))) AND ts < days_add((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)), 1) AND session_id != '00000000-0000-0000-0000-000000000000' AND event = '$pageview' AND (browser = {p2:String}) AND starts_with(pathname, {p3:String}))
  GROUP BY session_id
  HAVING st >= (cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))) AND st < (least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) AND pv > 0 AND bot = 0
) AS _ket_d2 GROUP BY b
  ) AS _ket_d3
  GROUP BY b
  ) AS f ON f.b = g.b
  ORDER BY b
) AS _ket_d4
ORDER BY b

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
-- no Doris equivalent: ket_canon
SELECT pathname AS value, approx_count_distinct(ket_canon(user_id)) AS vis, count(*) AS pvs
FROM ket.events WHERE env_id = {env:UUID} AND ts >= (cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))) AND ts < (least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) AND event = '$pageview' AND is_bot = 0 AND (browser = {p0:String}) AND starts_with(pathname, {p1:String})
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
-- no Doris equivalent: ket_canon
SELECT dim, value, vis, ses, bounces, convs FROM (SELECT *, row_number() OVER (PARTITION BY dim ORDER BY dim, vis DESC, ses DESC, value) AS _ket_rn FROM (SELECT struct_element(d, 1) AS dim, struct_element(d, 2) AS value, approx_count_distinct(u) AS vis, count(*) AS ses, coalesce(sum(CASE WHEN bounce THEN 1 ELSE 0 END), 0) AS bounces,
       coalesce(sum(CASE WHEN conv THEN 1 ELSE 0 END), 0) AS convs
FROM (SELECT ket_canon(any_value(user_id)) AS u, min(start_ts) AS st, max(end_ts) AS et,
         sum(pageview_count) AS pv, sum(screen_count) AS sc, max(is_bot) AS bot,
         cast(unix_timestamp(et) * 1000 AS BIGINT) - cast(unix_timestamp(st) * 1000 AS BIGINT) AS dur_ms,
         pv + sc <= 1 AND dur_ms < 10000 AS bounce, session_id IN (SELECT session_id FROM ket.events WHERE env_id = {env:UUID} AND ts >= (cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))) AND ts < days_add((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)), 1) AND session_id != '00000000-0000-0000-0000-000000000000' AND ((event = {p2:String}) OR (event = '$pageview' AND regexp(pathname, {p3:String}))) AND (browser = {p0:String}) AND starts_with(pathname, {p1:String})) AS conv,
         min_by_merge(entry_page) AS ep, max_by_merge(exit_page) AS xp,
         if(ep = '', min_by_merge(entry_pathname), ep) AS d_entry,
         if(xp = '', parse_url(max_by_merge(exit_url), 'PATH'), xp) AS d_exit,
         min_by_merge(referring_domain) AS d_ref, min_by_merge(utm_source) AS d_src,
         min_by_merge(utm_medium) AS d_med, min_by_merge(utm_campaign) AS d_cmp,
         min_by_merge(utm_content) AS d_cnt, min_by_merge(utm_term) AS d_trm,
         min_by_merge(click_id) AS d_click, CASE WHEN (d_ref = '' AND d_src = '' AND d_med = '' AND d_click = '') THEN 'Direct' WHEN ((array_contains(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) AND regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')) THEN 'Paid Shopping' WHEN (array_contains(['gclid', 'gbraid', 'wbraid', 'msclkid'], d_click) OR ((array_contains(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) AND regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$'))) THEN 'Paid Search' WHEN (array_contains(['ttclid', 'li_fat_id', 'twclid'], d_click) OR ((array_contains(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) AND regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$'))) THEN 'Paid Social' WHEN ((array_contains(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) AND regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')) THEN 'Paid Video' WHEN (array_contains(['display', 'banner', 'expandable', 'interstitial', 'cpm'], lower(d_med))) THEN 'Display' WHEN (regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')) THEN 'Paid Other' WHEN ((array_contains(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]))) THEN 'Organic Shopping' WHEN ((array_contains(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) OR array_contains(['social', 'social-network', 'social-media', 'sm', 'social_network', 'social_media'], lower(d_med)) OR d_click = 'fbclid') THEN 'Organic Social' WHEN ((array_contains(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) OR regexp(lower(d_med), 'video')) THEN 'Organic Video' WHEN (array_contains(['chatgpt.com', 'chat.openai.com', 'perplexity.ai', 'gemini.google.com', 'claude.ai', 'copilot.microsoft.com', 'deepseek.com', 'meta.ai', 'grok.com', 'you.com', 'phind.com'], regexp_replace_one(lower(d_ref), '^www[.]', '')) OR array_contains(['chatgpt.com', 'chat.openai.com', 'perplexity.ai', 'gemini.google.com', 'claude.ai', 'copilot.microsoft.com', 'deepseek.com', 'meta.ai', 'grok.com', 'you.com', 'phind.com'], regexp_replace_one(lower(d_src), '^www[.]', '')) OR array_contains(['chatgpt', 'openai', 'perplexity', 'claude', 'gemini', 'copilot', 'deepseek', 'grok', 'phind'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) THEN 'AI Assistant' WHEN ((array_contains(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) OR lower(d_med) = 'organic') THEN 'Organic Search' WHEN ((array_contains(['email', 'e-mail', 'mail', 'newsletter', 'gmail', 'outlook'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['email', 'e-mail', 'mail', 'newsletter', 'gmail', 'outlook'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) OR array_contains(['email', 'e-mail', 'e_mail', 'newsletter'], lower(d_med))) THEN 'Email' WHEN (lower(d_med) = 'affiliate') THEN 'Affiliate' WHEN (lower(d_src) = 'sms' OR lower(d_med) = 'sms') THEN 'SMS' WHEN (ends_with(lower(d_med), 'push') OR regexp(lower(d_med), 'mobile|notification')) THEN 'Push' WHEN (d_ref != '' OR array_contains(['referral', 'app', 'link'], lower(d_med))) THEN 'Referral' ELSE 'Unknown' END AS d_chan,
         min_by_merge(device_type) AS d_dev, min_by_merge(browser) AS d_brw, min_by_merge(os) AS d_os,
         min_by_merge(screen) AS d_scr, min_by_merge(country_code) AS d_ctry,
         min_by_merge(region) AS d_reg, min_by_merge(city) AS d_city, min_by_merge(locale) AS d_lang,
         min_by_merge(host) AS d_host
  FROM ket.sessions
  WHERE env_id = {env:UUID}
    AND to_date(from_millisecond(cast(conv(substr(replace(session_id, '-', ''), 1, 12), 16, 10) AS BIGINT))) IN (SELECT to_date(from_millisecond(cast(conv(substr(replace(session_id, '-', ''), 1, 12), 16, 10) AS BIGINT))) FROM (SELECT session_id FROM ket.events WHERE env_id = {env:UUID} AND ts >= (cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))) AND ts < days_add((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)), 1) AND session_id != '00000000-0000-0000-0000-000000000000' AND event = '$pageview' AND (browser = {p0:String}) AND starts_with(pathname, {p1:String})) AS _ket_d1)
    AND session_id IN (SELECT session_id FROM ket.events WHERE env_id = {env:UUID} AND ts >= (cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))) AND ts < days_add((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)), 1) AND session_id != '00000000-0000-0000-0000-000000000000' AND event = '$pageview' AND (browser = {p0:String}) AND starts_with(pathname, {p1:String}))
  GROUP BY session_id
  HAVING st >= (cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))) AND st < (least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) AND pv > 0 AND bot = 0
) AS _ket_d2
LATERAL VIEW explode([struct('entry_pages', cast(d_entry AS STRING)), struct('exit_pages', cast(d_exit AS STRING)), struct('referrers', cast(d_ref AS STRING)), struct('channel_types', cast(d_chan AS STRING)), struct('utm_sources', cast(d_src AS STRING)), struct('utm_mediums', cast(d_med AS STRING)), struct('utm_campaigns', cast(d_cmp AS STRING)), struct('utm_contents', cast(d_cnt AS STRING)), struct('utm_terms', cast(d_trm AS STRING)), struct('device_types', cast(d_dev AS STRING)), struct('browsers', cast(d_brw AS STRING)), struct('os', cast(d_os AS STRING)), struct('screen_sizes', cast(d_scr AS STRING)), struct('countries', cast(d_ctry AS STRING)), struct('regions', cast(concat(d_ctry, '\t', d_reg) AS STRING)), struct('cities', cast(concat(d_ctry, '\t', d_city) AS STRING)), struct('languages', cast(d_lang AS STRING)), struct('hostnames', cast(d_host AS STRING))]) t_d AS d
GROUP BY dim, value) AS _ket_lb3) AS _ket_lb4 WHERE _ket_rn <= 10 ORDER BY dim, vis DESC, ses DESC, value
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
SELECT * FROM (
  SELECT 1 AS overall, '' AS value, count(*) AS n, percentile_array(if((ifnull(cast(cast(properties['$lcp'] AS STRING) AS DOUBLE), NULL) IS NOT NULL), ifnull(ifnull(cast(cast(properties['$lcp'] AS STRING) AS DOUBLE), NULL), 0), NULL), [0.5, 0.75, 0.9, 0.99]), count(ifnull(cast(cast(properties['$lcp'] AS STRING) AS DOUBLE), NULL)), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$lcp'] AS STRING) AS DOUBLE), NULL) <= 2500, 0) THEN 1 ELSE 0 END), 0), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$lcp'] AS STRING) AS DOUBLE), NULL) > 4000, 0) THEN 1 ELSE 0 END), 0),
       percentile_array(if((ifnull(cast(cast(properties['$inp'] AS STRING) AS DOUBLE), NULL) IS NOT NULL), ifnull(ifnull(cast(cast(properties['$inp'] AS STRING) AS DOUBLE), NULL), 0), NULL), [0.5, 0.75, 0.9, 0.99]), count(ifnull(cast(cast(properties['$inp'] AS STRING) AS DOUBLE), NULL)), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$inp'] AS STRING) AS DOUBLE), NULL) <= 200, 0) THEN 1 ELSE 0 END), 0), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$inp'] AS STRING) AS DOUBLE), NULL) > 500, 0) THEN 1 ELSE 0 END), 0),
       percentile_array(if((ifnull(cast(cast(properties['$cls'] AS STRING) AS DOUBLE), NULL) IS NOT NULL), ifnull(ifnull(cast(cast(properties['$cls'] AS STRING) AS DOUBLE), NULL), 0), NULL), [0.5, 0.75, 0.9, 0.99]), count(ifnull(cast(cast(properties['$cls'] AS STRING) AS DOUBLE), NULL)), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$cls'] AS STRING) AS DOUBLE), NULL) <= 0.1, 0) THEN 1 ELSE 0 END), 0), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$cls'] AS STRING) AS DOUBLE), NULL) > 0.25, 0) THEN 1 ELSE 0 END), 0),
       percentile_array(if((ifnull(cast(cast(properties['$fcp'] AS STRING) AS DOUBLE), NULL) IS NOT NULL), ifnull(ifnull(cast(cast(properties['$fcp'] AS STRING) AS DOUBLE), NULL), 0), NULL), [0.5, 0.75, 0.9, 0.99]), count(ifnull(cast(cast(properties['$fcp'] AS STRING) AS DOUBLE), NULL)), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$fcp'] AS STRING) AS DOUBLE), NULL) <= 1800, 0) THEN 1 ELSE 0 END), 0), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$fcp'] AS STRING) AS DOUBLE), NULL) > 3000, 0) THEN 1 ELSE 0 END), 0),
       percentile_array(if((ifnull(cast(cast(properties['$ttfb'] AS STRING) AS DOUBLE), NULL) IS NOT NULL), ifnull(ifnull(cast(cast(properties['$ttfb'] AS STRING) AS DOUBLE), NULL), 0), NULL), [0.5, 0.75, 0.9, 0.99]), count(ifnull(cast(cast(properties['$ttfb'] AS STRING) AS DOUBLE), NULL)), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$ttfb'] AS STRING) AS DOUBLE), NULL) <= 800, 0) THEN 1 ELSE 0 END), 0), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$ttfb'] AS STRING) AS DOUBLE), NULL) > 1800, 0) THEN 1 ELSE 0 END), 0)
  FROM ket.events WHERE env_id = {env:UUID} AND ts >= (cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))) AND ts < (least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) AND event = '$web_vitals' AND is_bot = 0 AND (browser = {p0:String}) AND starts_with(pathname, {p1:String})
  UNION ALL
  SELECT * FROM (
    SELECT 0 AS overall, pathname AS value, count(*) AS n, percentile_array(if((ifnull(cast(cast(properties['$lcp'] AS STRING) AS DOUBLE), NULL) IS NOT NULL), ifnull(ifnull(cast(cast(properties['$lcp'] AS STRING) AS DOUBLE), NULL), 0), NULL), [0.5, 0.75, 0.9, 0.99]), count(ifnull(cast(cast(properties['$lcp'] AS STRING) AS DOUBLE), NULL)), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$lcp'] AS STRING) AS DOUBLE), NULL) <= 2500, 0) THEN 1 ELSE 0 END), 0), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$lcp'] AS STRING) AS DOUBLE), NULL) > 4000, 0) THEN 1 ELSE 0 END), 0),
       percentile_array(if((ifnull(cast(cast(properties['$inp'] AS STRING) AS DOUBLE), NULL) IS NOT NULL), ifnull(ifnull(cast(cast(properties['$inp'] AS STRING) AS DOUBLE), NULL), 0), NULL), [0.5, 0.75, 0.9, 0.99]), count(ifnull(cast(cast(properties['$inp'] AS STRING) AS DOUBLE), NULL)), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$inp'] AS STRING) AS DOUBLE), NULL) <= 200, 0) THEN 1 ELSE 0 END), 0), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$inp'] AS STRING) AS DOUBLE), NULL) > 500, 0) THEN 1 ELSE 0 END), 0),
       percentile_array(if((ifnull(cast(cast(properties['$cls'] AS STRING) AS DOUBLE), NULL) IS NOT NULL), ifnull(ifnull(cast(cast(properties['$cls'] AS STRING) AS DOUBLE), NULL), 0), NULL), [0.5, 0.75, 0.9, 0.99]), count(ifnull(cast(cast(properties['$cls'] AS STRING) AS DOUBLE), NULL)), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$cls'] AS STRING) AS DOUBLE), NULL) <= 0.1, 0) THEN 1 ELSE 0 END), 0), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$cls'] AS STRING) AS DOUBLE), NULL) > 0.25, 0) THEN 1 ELSE 0 END), 0),
       percentile_array(if((ifnull(cast(cast(properties['$fcp'] AS STRING) AS DOUBLE), NULL) IS NOT NULL), ifnull(ifnull(cast(cast(properties['$fcp'] AS STRING) AS DOUBLE), NULL), 0), NULL), [0.5, 0.75, 0.9, 0.99]), count(ifnull(cast(cast(properties['$fcp'] AS STRING) AS DOUBLE), NULL)), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$fcp'] AS STRING) AS DOUBLE), NULL) <= 1800, 0) THEN 1 ELSE 0 END), 0), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$fcp'] AS STRING) AS DOUBLE), NULL) > 3000, 0) THEN 1 ELSE 0 END), 0),
       percentile_array(if((ifnull(cast(cast(properties['$ttfb'] AS STRING) AS DOUBLE), NULL) IS NOT NULL), ifnull(ifnull(cast(cast(properties['$ttfb'] AS STRING) AS DOUBLE), NULL), 0), NULL), [0.5, 0.75, 0.9, 0.99]), count(ifnull(cast(cast(properties['$ttfb'] AS STRING) AS DOUBLE), NULL)), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$ttfb'] AS STRING) AS DOUBLE), NULL) <= 800, 0) THEN 1 ELSE 0 END), 0), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$ttfb'] AS STRING) AS DOUBLE), NULL) > 1800, 0) THEN 1 ELSE 0 END), 0)
    FROM ket.events WHERE env_id = {env:UUID} AND ts >= (cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))) AND ts < (least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) AND event = '$web_vitals' AND is_bot = 0 AND (browser = {p0:String}) AND starts_with(pathname, {p1:String})
    GROUP BY value ORDER BY n DESC, value LIMIT 10
  ) AS _ket_d1
) AS _ket_d2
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
SELECT * FROM (
  SELECT 1 AS overall, '' AS value, count(*) AS n, avg(ifnull(cast(cast(properties['$prev_pageview_max_scroll_pct'] AS STRING) AS DOUBLE), NULL)), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$prev_pageview_max_scroll_pct'] AS STRING) AS DOUBLE), NULL) >= 75, 0) THEN 1 ELSE 0 END), 0), count(ifnull(cast(cast(properties['$prev_pageview_max_scroll_pct'] AS STRING) AS DOUBLE), NULL)), avg(ifnull(cast(cast(properties['$prev_pageview_duration_ms'] AS STRING) AS DOUBLE), NULL)) / 1000
  FROM ket.events WHERE env_id = {env:UUID} AND ts >= (cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))) AND ts < (least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) AND event = '$pageleave' AND is_bot = 0 AND (browser = {p0:String}) AND starts_with(pathname, {p1:String})
  UNION ALL
  SELECT * FROM (
    SELECT 0 AS overall, pathname AS value, count(*) AS n, avg(ifnull(cast(cast(properties['$prev_pageview_max_scroll_pct'] AS STRING) AS DOUBLE), NULL)), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$prev_pageview_max_scroll_pct'] AS STRING) AS DOUBLE), NULL) >= 75, 0) THEN 1 ELSE 0 END), 0), count(ifnull(cast(cast(properties['$prev_pageview_max_scroll_pct'] AS STRING) AS DOUBLE), NULL)), avg(ifnull(cast(cast(properties['$prev_pageview_duration_ms'] AS STRING) AS DOUBLE), NULL)) / 1000
    FROM ket.events WHERE env_id = {env:UUID} AND ts >= (cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))) AND ts < (least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) AND event = '$pageleave' AND is_bot = 0 AND (browser = {p0:String}) AND starts_with(pathname, {p1:String})
    GROUP BY value ORDER BY n DESC, value LIMIT 10
  ) AS _ket_d1
) AS _ket_d2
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
-- no Doris equivalent: ket_canon
SELECT regexp_extract(cast(properties['$elements_chain'] AS STRING), 'href="(https?://[^"]+)"', 1) AS value, approx_count_distinct(ket_canon(user_id)) AS vis, count(*) AS clicks
FROM ket.events WHERE env_id = {env:UUID} AND ts >= (cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))) AND ts < (least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) AND event = '$autocapture' AND cast(properties['$event_type'] AS STRING) = 'click' AND value != '' AND NOT array_contains([domain_without_www(url), regexp_replace_one(cast(host AS STRING), '^www[.]', ''), domain_without_www(cast(properties['$current_url'] AS STRING))], domain_without_www(value)) AND is_bot = 0 AND (browser = {p0:String}) AND starts_with(pathname, {p1:String})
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
-- no Doris equivalent: ket_canon
SELECT pathname AS value, approx_count_distinct(ket_canon(user_id)) AS vis, count(*) AS pvs
FROM ket.events WHERE env_id = {env:UUID} AND ts >= (cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))) AND ts < (least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) AND event = '$pageview' AND regexp(cast(properties['$title'] AS STRING), '(^|[^0-9])404([^0-9]|$)|(?i:not found)') AND is_bot = 0 AND (browser = {p0:String}) AND starts_with(pathname, {p1:String})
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
-- no Doris equivalent: ket_canon
SELECT approx_count_distinct(if((event = {p0:String}), ket_canon(user_id), NULL)), coalesce(sum(CASE WHEN (event = {p0:String}) THEN 1 ELSE 0 END), 0), approx_count_distinct(if((event = '$pageview' AND regexp(pathname, {p1:String})), ket_canon(user_id), NULL)), coalesce(sum(CASE WHEN (event = '$pageview' AND regexp(pathname, {p1:String})) THEN 1 ELSE 0 END), 0) FROM ket.events WHERE env_id = {env:UUID} AND ts >= (cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))) AND ts < (least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) AND ((event = {p0:String}) OR (event = '$pageview' AND regexp(pathname, {p1:String}))) AND is_bot = 0 AND (browser = {p2:String}) AND starts_with(pathname, {p3:String})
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
-- no Doris equivalent: ket_canon
SELECT p.pvs, p.vis, s.ses, s.bounces, s.avg_dur
FROM (SELECT count(*) AS pvs, approx_count_distinct(ket_canon(user_id)) AS vis FROM ket.events WHERE env_id = {env:UUID} AND ts >= (cast(date_trunc(from_millisecond(cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT) - (cast(unix_timestamp((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))) * 1000 AS BIGINT) - cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT))), 'hour') AS DATETIME(3))) AND ts < ((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) AND event = '$pageview' AND is_bot = 0 AND (browser = {p0:String}) AND starts_with(pathname, {p1:String})) AS p
CROSS JOIN (
  SELECT count(*) AS ses, coalesce(sum(CASE WHEN bounce THEN 1 ELSE 0 END), 0) AS bounces, avg(dur_ms) / 1000 AS avg_dur FROM (SELECT ket_canon(any_value(user_id)) AS u, min(start_ts) AS st, max(end_ts) AS et,
         sum(pageview_count) AS pv, sum(screen_count) AS sc, max(is_bot) AS bot,
         cast(unix_timestamp(et) * 1000 AS BIGINT) - cast(unix_timestamp(st) * 1000 AS BIGINT) AS dur_ms,
         pv + sc <= 1 AND dur_ms < 10000 AS bounce, session_id IN (SELECT session_id FROM ket.events WHERE env_id = {env:UUID} AND ts >= (cast(date_trunc(from_millisecond(cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT) - (cast(unix_timestamp((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))) * 1000 AS BIGINT) - cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT))), 'hour') AS DATETIME(3))) AND ts < days_add(((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))), 1) AND session_id != '00000000-0000-0000-0000-000000000000' AND ((event = {p4:String}) OR (event = '$pageview' AND regexp(pathname, {p5:String}))) AND (browser = {p2:String}) AND starts_with(pathname, {p3:String})) AS conv,
         min_by_merge(entry_page) AS ep, max_by_merge(exit_page) AS xp,
         if(ep = '', min_by_merge(entry_pathname), ep) AS d_entry,
         if(xp = '', parse_url(max_by_merge(exit_url), 'PATH'), xp) AS d_exit,
         min_by_merge(referring_domain) AS d_ref, min_by_merge(utm_source) AS d_src,
         min_by_merge(utm_medium) AS d_med, min_by_merge(utm_campaign) AS d_cmp,
         min_by_merge(utm_content) AS d_cnt, min_by_merge(utm_term) AS d_trm,
         min_by_merge(click_id) AS d_click, CASE WHEN (d_ref = '' AND d_src = '' AND d_med = '' AND d_click = '') THEN 'Direct' WHEN ((array_contains(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) AND regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')) THEN 'Paid Shopping' WHEN (array_contains(['gclid', 'gbraid', 'wbraid', 'msclkid'], d_click) OR ((array_contains(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) AND regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$'))) THEN 'Paid Search' WHEN (array_contains(['ttclid', 'li_fat_id', 'twclid'], d_click) OR ((array_contains(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) AND regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$'))) THEN 'Paid Social' WHEN ((array_contains(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) AND regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')) THEN 'Paid Video' WHEN (array_contains(['display', 'banner', 'expandable', 'interstitial', 'cpm'], lower(d_med))) THEN 'Display' WHEN (regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')) THEN 'Paid Other' WHEN ((array_contains(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]))) THEN 'Organic Shopping' WHEN ((array_contains(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) OR array_contains(['social', 'social-network', 'social-media', 'sm', 'social_network', 'social_media'], lower(d_med)) OR d_click = 'fbclid') THEN 'Organic Social' WHEN ((array_contains(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) OR regexp(lower(d_med), 'video')) THEN 'Organic Video' WHEN (array_contains(['chatgpt.com', 'chat.openai.com', 'perplexity.ai', 'gemini.google.com', 'claude.ai', 'copilot.microsoft.com', 'deepseek.com', 'meta.ai', 'grok.com', 'you.com', 'phind.com'], regexp_replace_one(lower(d_ref), '^www[.]', '')) OR array_contains(['chatgpt.com', 'chat.openai.com', 'perplexity.ai', 'gemini.google.com', 'claude.ai', 'copilot.microsoft.com', 'deepseek.com', 'meta.ai', 'grok.com', 'you.com', 'phind.com'], regexp_replace_one(lower(d_src), '^www[.]', '')) OR array_contains(['chatgpt', 'openai', 'perplexity', 'claude', 'gemini', 'copilot', 'deepseek', 'grok', 'phind'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) THEN 'AI Assistant' WHEN ((array_contains(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) OR lower(d_med) = 'organic') THEN 'Organic Search' WHEN ((array_contains(['email', 'e-mail', 'mail', 'newsletter', 'gmail', 'outlook'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['email', 'e-mail', 'mail', 'newsletter', 'gmail', 'outlook'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) OR array_contains(['email', 'e-mail', 'e_mail', 'newsletter'], lower(d_med))) THEN 'Email' WHEN (lower(d_med) = 'affiliate') THEN 'Affiliate' WHEN (lower(d_src) = 'sms' OR lower(d_med) = 'sms') THEN 'SMS' WHEN (ends_with(lower(d_med), 'push') OR regexp(lower(d_med), 'mobile|notification')) THEN 'Push' WHEN (d_ref != '' OR array_contains(['referral', 'app', 'link'], lower(d_med))) THEN 'Referral' ELSE 'Unknown' END AS d_chan,
         min_by_merge(device_type) AS d_dev, min_by_merge(browser) AS d_brw, min_by_merge(os) AS d_os,
         min_by_merge(screen) AS d_scr, min_by_merge(country_code) AS d_ctry,
         min_by_merge(region) AS d_reg, min_by_merge(city) AS d_city, min_by_merge(locale) AS d_lang,
         min_by_merge(host) AS d_host
  FROM ket.sessions
  WHERE env_id = {env:UUID}
    AND to_date(from_millisecond(cast(conv(substr(replace(session_id, '-', ''), 1, 12), 16, 10) AS BIGINT))) IN (SELECT to_date(from_millisecond(cast(conv(substr(replace(session_id, '-', ''), 1, 12), 16, 10) AS BIGINT))) FROM (SELECT session_id FROM ket.events WHERE env_id = {env:UUID} AND ts >= (cast(date_trunc(from_millisecond(cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT) - (cast(unix_timestamp((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))) * 1000 AS BIGINT) - cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT))), 'hour') AS DATETIME(3))) AND ts < days_add(((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))), 1) AND session_id != '00000000-0000-0000-0000-000000000000' AND event = '$pageview' AND (browser = {p2:String}) AND starts_with(pathname, {p3:String})) AS _ket_d1)
    AND session_id IN (SELECT session_id FROM ket.events WHERE env_id = {env:UUID} AND ts >= (cast(date_trunc(from_millisecond(cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT) - (cast(unix_timestamp((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))) * 1000 AS BIGINT) - cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT))), 'hour') AS DATETIME(3))) AND ts < days_add(((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))), 1) AND session_id != '00000000-0000-0000-0000-000000000000' AND event = '$pageview' AND (browser = {p2:String}) AND starts_with(pathname, {p3:String}))
  GROUP BY session_id
  HAVING st >= (cast(date_trunc(from_millisecond(cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT) - (cast(unix_timestamp((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))) * 1000 AS BIGINT) - cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT))), 'hour') AS DATETIME(3))) AND st < ((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) AND pv > 0 AND bot = 0
) AS _ket_d2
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
-- no Doris equivalent: ket_canon
SELECT cast(unix_timestamp(b) AS BIGINT) AS ts, concat(date_format(convert_tz(b, 'UTC', {tz:String}), '%Y-%m-%dT%H:%i:%S'), concat(if(timestampdiff(MINUTE, b, convert_tz(b, 'UTC', {tz:String})) < 0, '-', '+'), lpad(cast(abs(timestampdiff(MINUTE, b, convert_tz(b, 'UTC', {tz:String}))) DIV 60 AS STRING), 2, '0'), lpad(cast(abs(timestampdiff(MINUTE, b, convert_tz(b, 'UTC', {tz:String}))) % 60 AS STRING), 2, '0'))) AS bucket, pvs, vis, ses
FROM (
  SELECT g.b AS b, ifnull(f.pvs, 0) AS pvs, ifnull(f.vis, 0) AS vis, ifnull(f.ses, 0) AS ses
  FROM (SELECT b FROM (SELECT hours_add((date_trunc((cast(date_trunc(from_millisecond(cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT) - (cast(unix_timestamp((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))) * 1000 AS BIGINT) - cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT))), 'hour') AS DATETIME(3))), 'hour')), _ket_i) AS b FROM (SELECT 1) AS _ket_one LATERAL VIEW explode(array_range(0, timestampdiff(HOUR, (date_trunc((cast(date_trunc(from_millisecond(cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT) - (cast(unix_timestamp((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))) * 1000 AS BIGINT) - cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT))), 'hour') AS DATETIME(3))), 'hour')), (cast(((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) + INTERVAL 999 MILLISECOND AS DATETIME))) + 1)) _ket_g AS _ket_i) AS _ket_gr WHERE b < (cast(((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) + INTERVAL 999 MILLISECOND AS DATETIME))) AS g
  LEFT JOIN (
  SELECT b, sum(pvs) AS pvs, sum(vis) AS vis, sum(ses) AS ses FROM (
    SELECT cast(date_trunc(ts, 'hour') AS DATETIME) AS b, cast(count(*) AS BIGINT) AS pvs, cast(approx_count_distinct(ket_canon(user_id)) AS BIGINT) AS vis, cast(0 AS BIGINT) AS ses
    FROM ket.events WHERE env_id = {env:UUID} AND ts >= (cast(date_trunc(from_millisecond(cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT) - (cast(unix_timestamp((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))) * 1000 AS BIGINT) - cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT))), 'hour') AS DATETIME(3))) AND ts < ((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) AND event = '$pageview' AND is_bot = 0 AND (browser = {p0:String}) AND starts_with(pathname, {p1:String}) GROUP BY b
    UNION ALL
    SELECT cast(date_trunc(st, 'hour') AS DATETIME) AS b, cast(0 AS BIGINT) AS pvs, cast(0 AS BIGINT) AS vis, cast(count(*) AS BIGINT) AS ses
    FROM (SELECT ket_canon(any_value(user_id)) AS u, min(start_ts) AS st, max(end_ts) AS et,
         sum(pageview_count) AS pv, sum(screen_count) AS sc, max(is_bot) AS bot,
         cast(unix_timestamp(et) * 1000 AS BIGINT) - cast(unix_timestamp(st) * 1000 AS BIGINT) AS dur_ms,
         pv + sc <= 1 AND dur_ms < 10000 AS bounce, session_id IN (SELECT session_id FROM ket.events WHERE env_id = {env:UUID} AND ts >= (cast(date_trunc(from_millisecond(cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT) - (cast(unix_timestamp((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))) * 1000 AS BIGINT) - cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT))), 'hour') AS DATETIME(3))) AND ts < days_add(((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))), 1) AND session_id != '00000000-0000-0000-0000-000000000000' AND ((event = {p4:String}) OR (event = '$pageview' AND regexp(pathname, {p5:String}))) AND (browser = {p2:String}) AND starts_with(pathname, {p3:String})) AS conv,
         min_by_merge(entry_page) AS ep, max_by_merge(exit_page) AS xp,
         if(ep = '', min_by_merge(entry_pathname), ep) AS d_entry,
         if(xp = '', parse_url(max_by_merge(exit_url), 'PATH'), xp) AS d_exit,
         min_by_merge(referring_domain) AS d_ref, min_by_merge(utm_source) AS d_src,
         min_by_merge(utm_medium) AS d_med, min_by_merge(utm_campaign) AS d_cmp,
         min_by_merge(utm_content) AS d_cnt, min_by_merge(utm_term) AS d_trm,
         min_by_merge(click_id) AS d_click, CASE WHEN (d_ref = '' AND d_src = '' AND d_med = '' AND d_click = '') THEN 'Direct' WHEN ((array_contains(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) AND regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')) THEN 'Paid Shopping' WHEN (array_contains(['gclid', 'gbraid', 'wbraid', 'msclkid'], d_click) OR ((array_contains(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) AND regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$'))) THEN 'Paid Search' WHEN (array_contains(['ttclid', 'li_fat_id', 'twclid'], d_click) OR ((array_contains(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) AND regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$'))) THEN 'Paid Social' WHEN ((array_contains(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) AND regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')) THEN 'Paid Video' WHEN (array_contains(['display', 'banner', 'expandable', 'interstitial', 'cpm'], lower(d_med))) THEN 'Display' WHEN (regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')) THEN 'Paid Other' WHEN ((array_contains(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]))) THEN 'Organic Shopping' WHEN ((array_contains(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) OR array_contains(['social', 'social-network', 'social-media', 'sm', 'social_network', 'social_media'], lower(d_med)) OR d_click = 'fbclid') THEN 'Organic Social' WHEN ((array_contains(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) OR regexp(lower(d_med), 'video')) THEN 'Organic Video' WHEN (array_contains(['chatgpt.com', 'chat.openai.com', 'perplexity.ai', 'gemini.google.com', 'claude.ai', 'copilot.microsoft.com', 'deepseek.com', 'meta.ai', 'grok.com', 'you.com', 'phind.com'], regexp_replace_one(lower(d_ref), '^www[.]', '')) OR array_contains(['chatgpt.com', 'chat.openai.com', 'perplexity.ai', 'gemini.google.com', 'claude.ai', 'copilot.microsoft.com', 'deepseek.com', 'meta.ai', 'grok.com', 'you.com', 'phind.com'], regexp_replace_one(lower(d_src), '^www[.]', '')) OR array_contains(['chatgpt', 'openai', 'perplexity', 'claude', 'gemini', 'copilot', 'deepseek', 'grok', 'phind'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) THEN 'AI Assistant' WHEN ((array_contains(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) OR lower(d_med) = 'organic') THEN 'Organic Search' WHEN ((array_contains(['email', 'e-mail', 'mail', 'newsletter', 'gmail', 'outlook'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['email', 'e-mail', 'mail', 'newsletter', 'gmail', 'outlook'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) OR array_contains(['email', 'e-mail', 'e_mail', 'newsletter'], lower(d_med))) THEN 'Email' WHEN (lower(d_med) = 'affiliate') THEN 'Affiliate' WHEN (lower(d_src) = 'sms' OR lower(d_med) = 'sms') THEN 'SMS' WHEN (ends_with(lower(d_med), 'push') OR regexp(lower(d_med), 'mobile|notification')) THEN 'Push' WHEN (d_ref != '' OR array_contains(['referral', 'app', 'link'], lower(d_med))) THEN 'Referral' ELSE 'Unknown' END AS d_chan,
         min_by_merge(device_type) AS d_dev, min_by_merge(browser) AS d_brw, min_by_merge(os) AS d_os,
         min_by_merge(screen) AS d_scr, min_by_merge(country_code) AS d_ctry,
         min_by_merge(region) AS d_reg, min_by_merge(city) AS d_city, min_by_merge(locale) AS d_lang,
         min_by_merge(host) AS d_host
  FROM ket.sessions
  WHERE env_id = {env:UUID}
    AND to_date(from_millisecond(cast(conv(substr(replace(session_id, '-', ''), 1, 12), 16, 10) AS BIGINT))) IN (SELECT to_date(from_millisecond(cast(conv(substr(replace(session_id, '-', ''), 1, 12), 16, 10) AS BIGINT))) FROM (SELECT session_id FROM ket.events WHERE env_id = {env:UUID} AND ts >= (cast(date_trunc(from_millisecond(cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT) - (cast(unix_timestamp((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))) * 1000 AS BIGINT) - cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT))), 'hour') AS DATETIME(3))) AND ts < days_add(((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))), 1) AND session_id != '00000000-0000-0000-0000-000000000000' AND event = '$pageview' AND (browser = {p2:String}) AND starts_with(pathname, {p3:String})) AS _ket_d1)
    AND session_id IN (SELECT session_id FROM ket.events WHERE env_id = {env:UUID} AND ts >= (cast(date_trunc(from_millisecond(cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT) - (cast(unix_timestamp((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))) * 1000 AS BIGINT) - cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT))), 'hour') AS DATETIME(3))) AND ts < days_add(((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))), 1) AND session_id != '00000000-0000-0000-0000-000000000000' AND event = '$pageview' AND (browser = {p2:String}) AND starts_with(pathname, {p3:String}))
  GROUP BY session_id
  HAVING st >= (cast(date_trunc(from_millisecond(cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT) - (cast(unix_timestamp((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))) * 1000 AS BIGINT) - cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT))), 'hour') AS DATETIME(3))) AND st < ((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) AND pv > 0 AND bot = 0
) AS _ket_d2 GROUP BY b
  ) AS _ket_d3
  GROUP BY b
  ) AS f ON f.b = g.b
  ORDER BY b
) AS _ket_d4
ORDER BY b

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
-- no Doris equivalent: ket_canon
SELECT pathname AS value, approx_count_distinct(ket_canon(user_id)) AS vis, count(*) AS pvs
FROM ket.events WHERE env_id = {env:UUID} AND ts >= (cast(date_trunc(from_millisecond(cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT) - (cast(unix_timestamp((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))) * 1000 AS BIGINT) - cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT))), 'hour') AS DATETIME(3))) AND ts < ((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) AND event = '$pageview' AND is_bot = 0 AND (browser = {p0:String}) AND starts_with(pathname, {p1:String})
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
-- no Doris equivalent: ket_canon
SELECT dim, value, vis, ses, bounces, convs FROM (SELECT *, row_number() OVER (PARTITION BY dim ORDER BY dim, vis DESC, ses DESC, value) AS _ket_rn FROM (SELECT struct_element(d, 1) AS dim, struct_element(d, 2) AS value, approx_count_distinct(u) AS vis, count(*) AS ses, coalesce(sum(CASE WHEN bounce THEN 1 ELSE 0 END), 0) AS bounces,
       coalesce(sum(CASE WHEN conv THEN 1 ELSE 0 END), 0) AS convs
FROM (SELECT ket_canon(any_value(user_id)) AS u, min(start_ts) AS st, max(end_ts) AS et,
         sum(pageview_count) AS pv, sum(screen_count) AS sc, max(is_bot) AS bot,
         cast(unix_timestamp(et) * 1000 AS BIGINT) - cast(unix_timestamp(st) * 1000 AS BIGINT) AS dur_ms,
         pv + sc <= 1 AND dur_ms < 10000 AS bounce, session_id IN (SELECT session_id FROM ket.events WHERE env_id = {env:UUID} AND ts >= (cast(date_trunc(from_millisecond(cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT) - (cast(unix_timestamp((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))) * 1000 AS BIGINT) - cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT))), 'hour') AS DATETIME(3))) AND ts < days_add(((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))), 1) AND session_id != '00000000-0000-0000-0000-000000000000' AND ((event = {p2:String}) OR (event = '$pageview' AND regexp(pathname, {p3:String}))) AND (browser = {p0:String}) AND starts_with(pathname, {p1:String})) AS conv,
         min_by_merge(entry_page) AS ep, max_by_merge(exit_page) AS xp,
         if(ep = '', min_by_merge(entry_pathname), ep) AS d_entry,
         if(xp = '', parse_url(max_by_merge(exit_url), 'PATH'), xp) AS d_exit,
         min_by_merge(referring_domain) AS d_ref, min_by_merge(utm_source) AS d_src,
         min_by_merge(utm_medium) AS d_med, min_by_merge(utm_campaign) AS d_cmp,
         min_by_merge(utm_content) AS d_cnt, min_by_merge(utm_term) AS d_trm,
         min_by_merge(click_id) AS d_click, CASE WHEN (d_ref = '' AND d_src = '' AND d_med = '' AND d_click = '') THEN 'Direct' WHEN ((array_contains(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) AND regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')) THEN 'Paid Shopping' WHEN (array_contains(['gclid', 'gbraid', 'wbraid', 'msclkid'], d_click) OR ((array_contains(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) AND regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$'))) THEN 'Paid Search' WHEN (array_contains(['ttclid', 'li_fat_id', 'twclid'], d_click) OR ((array_contains(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) AND regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$'))) THEN 'Paid Social' WHEN ((array_contains(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) AND regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')) THEN 'Paid Video' WHEN (array_contains(['display', 'banner', 'expandable', 'interstitial', 'cpm'], lower(d_med))) THEN 'Display' WHEN (regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')) THEN 'Paid Other' WHEN ((array_contains(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]))) THEN 'Organic Shopping' WHEN ((array_contains(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) OR array_contains(['social', 'social-network', 'social-media', 'sm', 'social_network', 'social_media'], lower(d_med)) OR d_click = 'fbclid') THEN 'Organic Social' WHEN ((array_contains(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) OR regexp(lower(d_med), 'video')) THEN 'Organic Video' WHEN (array_contains(['chatgpt.com', 'chat.openai.com', 'perplexity.ai', 'gemini.google.com', 'claude.ai', 'copilot.microsoft.com', 'deepseek.com', 'meta.ai', 'grok.com', 'you.com', 'phind.com'], regexp_replace_one(lower(d_ref), '^www[.]', '')) OR array_contains(['chatgpt.com', 'chat.openai.com', 'perplexity.ai', 'gemini.google.com', 'claude.ai', 'copilot.microsoft.com', 'deepseek.com', 'meta.ai', 'grok.com', 'you.com', 'phind.com'], regexp_replace_one(lower(d_src), '^www[.]', '')) OR array_contains(['chatgpt', 'openai', 'perplexity', 'claude', 'gemini', 'copilot', 'deepseek', 'grok', 'phind'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) THEN 'AI Assistant' WHEN ((array_contains(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) OR lower(d_med) = 'organic') THEN 'Organic Search' WHEN ((array_contains(['email', 'e-mail', 'mail', 'newsletter', 'gmail', 'outlook'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['email', 'e-mail', 'mail', 'newsletter', 'gmail', 'outlook'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) OR array_contains(['email', 'e-mail', 'e_mail', 'newsletter'], lower(d_med))) THEN 'Email' WHEN (lower(d_med) = 'affiliate') THEN 'Affiliate' WHEN (lower(d_src) = 'sms' OR lower(d_med) = 'sms') THEN 'SMS' WHEN (ends_with(lower(d_med), 'push') OR regexp(lower(d_med), 'mobile|notification')) THEN 'Push' WHEN (d_ref != '' OR array_contains(['referral', 'app', 'link'], lower(d_med))) THEN 'Referral' ELSE 'Unknown' END AS d_chan,
         min_by_merge(device_type) AS d_dev, min_by_merge(browser) AS d_brw, min_by_merge(os) AS d_os,
         min_by_merge(screen) AS d_scr, min_by_merge(country_code) AS d_ctry,
         min_by_merge(region) AS d_reg, min_by_merge(city) AS d_city, min_by_merge(locale) AS d_lang,
         min_by_merge(host) AS d_host
  FROM ket.sessions
  WHERE env_id = {env:UUID}
    AND to_date(from_millisecond(cast(conv(substr(replace(session_id, '-', ''), 1, 12), 16, 10) AS BIGINT))) IN (SELECT to_date(from_millisecond(cast(conv(substr(replace(session_id, '-', ''), 1, 12), 16, 10) AS BIGINT))) FROM (SELECT session_id FROM ket.events WHERE env_id = {env:UUID} AND ts >= (cast(date_trunc(from_millisecond(cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT) - (cast(unix_timestamp((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))) * 1000 AS BIGINT) - cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT))), 'hour') AS DATETIME(3))) AND ts < days_add(((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))), 1) AND session_id != '00000000-0000-0000-0000-000000000000' AND event = '$pageview' AND (browser = {p0:String}) AND starts_with(pathname, {p1:String})) AS _ket_d1)
    AND session_id IN (SELECT session_id FROM ket.events WHERE env_id = {env:UUID} AND ts >= (cast(date_trunc(from_millisecond(cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT) - (cast(unix_timestamp((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))) * 1000 AS BIGINT) - cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT))), 'hour') AS DATETIME(3))) AND ts < days_add(((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))), 1) AND session_id != '00000000-0000-0000-0000-000000000000' AND event = '$pageview' AND (browser = {p0:String}) AND starts_with(pathname, {p1:String}))
  GROUP BY session_id
  HAVING st >= (cast(date_trunc(from_millisecond(cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT) - (cast(unix_timestamp((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))) * 1000 AS BIGINT) - cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT))), 'hour') AS DATETIME(3))) AND st < ((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) AND pv > 0 AND bot = 0
) AS _ket_d2
LATERAL VIEW explode([struct('entry_pages', cast(d_entry AS STRING)), struct('exit_pages', cast(d_exit AS STRING)), struct('referrers', cast(d_ref AS STRING)), struct('channel_types', cast(d_chan AS STRING)), struct('utm_sources', cast(d_src AS STRING)), struct('utm_mediums', cast(d_med AS STRING)), struct('utm_campaigns', cast(d_cmp AS STRING)), struct('utm_contents', cast(d_cnt AS STRING)), struct('utm_terms', cast(d_trm AS STRING)), struct('device_types', cast(d_dev AS STRING)), struct('browsers', cast(d_brw AS STRING)), struct('os', cast(d_os AS STRING)), struct('screen_sizes', cast(d_scr AS STRING)), struct('countries', cast(d_ctry AS STRING)), struct('regions', cast(concat(d_ctry, '\t', d_reg) AS STRING)), struct('cities', cast(concat(d_ctry, '\t', d_city) AS STRING)), struct('languages', cast(d_lang AS STRING)), struct('hostnames', cast(d_host AS STRING))]) t_d AS d
GROUP BY dim, value) AS _ket_lb3) AS _ket_lb4 WHERE _ket_rn <= 10 ORDER BY dim, vis DESC, ses DESC, value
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
SELECT * FROM (
  SELECT 1 AS overall, '' AS value, count(*) AS n, percentile_array(if((ifnull(cast(cast(properties['$lcp'] AS STRING) AS DOUBLE), NULL) IS NOT NULL), ifnull(ifnull(cast(cast(properties['$lcp'] AS STRING) AS DOUBLE), NULL), 0), NULL), [0.5, 0.75, 0.9, 0.99]), count(ifnull(cast(cast(properties['$lcp'] AS STRING) AS DOUBLE), NULL)), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$lcp'] AS STRING) AS DOUBLE), NULL) <= 2500, 0) THEN 1 ELSE 0 END), 0), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$lcp'] AS STRING) AS DOUBLE), NULL) > 4000, 0) THEN 1 ELSE 0 END), 0),
       percentile_array(if((ifnull(cast(cast(properties['$inp'] AS STRING) AS DOUBLE), NULL) IS NOT NULL), ifnull(ifnull(cast(cast(properties['$inp'] AS STRING) AS DOUBLE), NULL), 0), NULL), [0.5, 0.75, 0.9, 0.99]), count(ifnull(cast(cast(properties['$inp'] AS STRING) AS DOUBLE), NULL)), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$inp'] AS STRING) AS DOUBLE), NULL) <= 200, 0) THEN 1 ELSE 0 END), 0), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$inp'] AS STRING) AS DOUBLE), NULL) > 500, 0) THEN 1 ELSE 0 END), 0),
       percentile_array(if((ifnull(cast(cast(properties['$cls'] AS STRING) AS DOUBLE), NULL) IS NOT NULL), ifnull(ifnull(cast(cast(properties['$cls'] AS STRING) AS DOUBLE), NULL), 0), NULL), [0.5, 0.75, 0.9, 0.99]), count(ifnull(cast(cast(properties['$cls'] AS STRING) AS DOUBLE), NULL)), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$cls'] AS STRING) AS DOUBLE), NULL) <= 0.1, 0) THEN 1 ELSE 0 END), 0), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$cls'] AS STRING) AS DOUBLE), NULL) > 0.25, 0) THEN 1 ELSE 0 END), 0),
       percentile_array(if((ifnull(cast(cast(properties['$fcp'] AS STRING) AS DOUBLE), NULL) IS NOT NULL), ifnull(ifnull(cast(cast(properties['$fcp'] AS STRING) AS DOUBLE), NULL), 0), NULL), [0.5, 0.75, 0.9, 0.99]), count(ifnull(cast(cast(properties['$fcp'] AS STRING) AS DOUBLE), NULL)), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$fcp'] AS STRING) AS DOUBLE), NULL) <= 1800, 0) THEN 1 ELSE 0 END), 0), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$fcp'] AS STRING) AS DOUBLE), NULL) > 3000, 0) THEN 1 ELSE 0 END), 0),
       percentile_array(if((ifnull(cast(cast(properties['$ttfb'] AS STRING) AS DOUBLE), NULL) IS NOT NULL), ifnull(ifnull(cast(cast(properties['$ttfb'] AS STRING) AS DOUBLE), NULL), 0), NULL), [0.5, 0.75, 0.9, 0.99]), count(ifnull(cast(cast(properties['$ttfb'] AS STRING) AS DOUBLE), NULL)), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$ttfb'] AS STRING) AS DOUBLE), NULL) <= 800, 0) THEN 1 ELSE 0 END), 0), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$ttfb'] AS STRING) AS DOUBLE), NULL) > 1800, 0) THEN 1 ELSE 0 END), 0)
  FROM ket.events WHERE env_id = {env:UUID} AND ts >= (cast(date_trunc(from_millisecond(cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT) - (cast(unix_timestamp((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))) * 1000 AS BIGINT) - cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT))), 'hour') AS DATETIME(3))) AND ts < ((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) AND event = '$web_vitals' AND is_bot = 0 AND (browser = {p0:String}) AND starts_with(pathname, {p1:String})
  UNION ALL
  SELECT * FROM (
    SELECT 0 AS overall, pathname AS value, count(*) AS n, percentile_array(if((ifnull(cast(cast(properties['$lcp'] AS STRING) AS DOUBLE), NULL) IS NOT NULL), ifnull(ifnull(cast(cast(properties['$lcp'] AS STRING) AS DOUBLE), NULL), 0), NULL), [0.5, 0.75, 0.9, 0.99]), count(ifnull(cast(cast(properties['$lcp'] AS STRING) AS DOUBLE), NULL)), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$lcp'] AS STRING) AS DOUBLE), NULL) <= 2500, 0) THEN 1 ELSE 0 END), 0), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$lcp'] AS STRING) AS DOUBLE), NULL) > 4000, 0) THEN 1 ELSE 0 END), 0),
       percentile_array(if((ifnull(cast(cast(properties['$inp'] AS STRING) AS DOUBLE), NULL) IS NOT NULL), ifnull(ifnull(cast(cast(properties['$inp'] AS STRING) AS DOUBLE), NULL), 0), NULL), [0.5, 0.75, 0.9, 0.99]), count(ifnull(cast(cast(properties['$inp'] AS STRING) AS DOUBLE), NULL)), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$inp'] AS STRING) AS DOUBLE), NULL) <= 200, 0) THEN 1 ELSE 0 END), 0), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$inp'] AS STRING) AS DOUBLE), NULL) > 500, 0) THEN 1 ELSE 0 END), 0),
       percentile_array(if((ifnull(cast(cast(properties['$cls'] AS STRING) AS DOUBLE), NULL) IS NOT NULL), ifnull(ifnull(cast(cast(properties['$cls'] AS STRING) AS DOUBLE), NULL), 0), NULL), [0.5, 0.75, 0.9, 0.99]), count(ifnull(cast(cast(properties['$cls'] AS STRING) AS DOUBLE), NULL)), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$cls'] AS STRING) AS DOUBLE), NULL) <= 0.1, 0) THEN 1 ELSE 0 END), 0), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$cls'] AS STRING) AS DOUBLE), NULL) > 0.25, 0) THEN 1 ELSE 0 END), 0),
       percentile_array(if((ifnull(cast(cast(properties['$fcp'] AS STRING) AS DOUBLE), NULL) IS NOT NULL), ifnull(ifnull(cast(cast(properties['$fcp'] AS STRING) AS DOUBLE), NULL), 0), NULL), [0.5, 0.75, 0.9, 0.99]), count(ifnull(cast(cast(properties['$fcp'] AS STRING) AS DOUBLE), NULL)), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$fcp'] AS STRING) AS DOUBLE), NULL) <= 1800, 0) THEN 1 ELSE 0 END), 0), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$fcp'] AS STRING) AS DOUBLE), NULL) > 3000, 0) THEN 1 ELSE 0 END), 0),
       percentile_array(if((ifnull(cast(cast(properties['$ttfb'] AS STRING) AS DOUBLE), NULL) IS NOT NULL), ifnull(ifnull(cast(cast(properties['$ttfb'] AS STRING) AS DOUBLE), NULL), 0), NULL), [0.5, 0.75, 0.9, 0.99]), count(ifnull(cast(cast(properties['$ttfb'] AS STRING) AS DOUBLE), NULL)), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$ttfb'] AS STRING) AS DOUBLE), NULL) <= 800, 0) THEN 1 ELSE 0 END), 0), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$ttfb'] AS STRING) AS DOUBLE), NULL) > 1800, 0) THEN 1 ELSE 0 END), 0)
    FROM ket.events WHERE env_id = {env:UUID} AND ts >= (cast(date_trunc(from_millisecond(cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT) - (cast(unix_timestamp((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))) * 1000 AS BIGINT) - cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT))), 'hour') AS DATETIME(3))) AND ts < ((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) AND event = '$web_vitals' AND is_bot = 0 AND (browser = {p0:String}) AND starts_with(pathname, {p1:String})
    GROUP BY value ORDER BY n DESC, value LIMIT 10
  ) AS _ket_d1
) AS _ket_d2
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
SELECT * FROM (
  SELECT 1 AS overall, '' AS value, count(*) AS n, avg(ifnull(cast(cast(properties['$prev_pageview_max_scroll_pct'] AS STRING) AS DOUBLE), NULL)), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$prev_pageview_max_scroll_pct'] AS STRING) AS DOUBLE), NULL) >= 75, 0) THEN 1 ELSE 0 END), 0), count(ifnull(cast(cast(properties['$prev_pageview_max_scroll_pct'] AS STRING) AS DOUBLE), NULL)), avg(ifnull(cast(cast(properties['$prev_pageview_duration_ms'] AS STRING) AS DOUBLE), NULL)) / 1000
  FROM ket.events WHERE env_id = {env:UUID} AND ts >= (cast(date_trunc(from_millisecond(cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT) - (cast(unix_timestamp((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))) * 1000 AS BIGINT) - cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT))), 'hour') AS DATETIME(3))) AND ts < ((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) AND event = '$pageleave' AND is_bot = 0 AND (browser = {p0:String}) AND starts_with(pathname, {p1:String})
  UNION ALL
  SELECT * FROM (
    SELECT 0 AS overall, pathname AS value, count(*) AS n, avg(ifnull(cast(cast(properties['$prev_pageview_max_scroll_pct'] AS STRING) AS DOUBLE), NULL)), coalesce(sum(CASE WHEN ifnull(ifnull(cast(cast(properties['$prev_pageview_max_scroll_pct'] AS STRING) AS DOUBLE), NULL) >= 75, 0) THEN 1 ELSE 0 END), 0), count(ifnull(cast(cast(properties['$prev_pageview_max_scroll_pct'] AS STRING) AS DOUBLE), NULL)), avg(ifnull(cast(cast(properties['$prev_pageview_duration_ms'] AS STRING) AS DOUBLE), NULL)) / 1000
    FROM ket.events WHERE env_id = {env:UUID} AND ts >= (cast(date_trunc(from_millisecond(cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT) - (cast(unix_timestamp((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))) * 1000 AS BIGINT) - cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT))), 'hour') AS DATETIME(3))) AND ts < ((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) AND event = '$pageleave' AND is_bot = 0 AND (browser = {p0:String}) AND starts_with(pathname, {p1:String})
    GROUP BY value ORDER BY n DESC, value LIMIT 10
  ) AS _ket_d1
) AS _ket_d2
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
-- no Doris equivalent: ket_canon
SELECT regexp_extract(cast(properties['$elements_chain'] AS STRING), 'href="(https?://[^"]+)"', 1) AS value, approx_count_distinct(ket_canon(user_id)) AS vis, count(*) AS clicks
FROM ket.events WHERE env_id = {env:UUID} AND ts >= (cast(date_trunc(from_millisecond(cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT) - (cast(unix_timestamp((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))) * 1000 AS BIGINT) - cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT))), 'hour') AS DATETIME(3))) AND ts < ((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) AND event = '$autocapture' AND cast(properties['$event_type'] AS STRING) = 'click' AND value != '' AND NOT array_contains([domain_without_www(url), regexp_replace_one(cast(host AS STRING), '^www[.]', ''), domain_without_www(cast(properties['$current_url'] AS STRING))], domain_without_www(value)) AND is_bot = 0 AND (browser = {p0:String}) AND starts_with(pathname, {p1:String})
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
-- no Doris equivalent: ket_canon
SELECT pathname AS value, approx_count_distinct(ket_canon(user_id)) AS vis, count(*) AS pvs
FROM ket.events WHERE env_id = {env:UUID} AND ts >= (cast(date_trunc(from_millisecond(cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT) - (cast(unix_timestamp((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))) * 1000 AS BIGINT) - cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT))), 'hour') AS DATETIME(3))) AND ts < ((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) AND event = '$pageview' AND regexp(cast(properties['$title'] AS STRING), '(^|[^0-9])404([^0-9]|$)|(?i:not found)') AND is_bot = 0 AND (browser = {p0:String}) AND starts_with(pathname, {p1:String})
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
-- no Doris equivalent: ket_canon
SELECT approx_count_distinct(if((event = {p0:String}), ket_canon(user_id), NULL)), coalesce(sum(CASE WHEN (event = {p0:String}) THEN 1 ELSE 0 END), 0), approx_count_distinct(if((event = '$pageview' AND regexp(pathname, {p1:String})), ket_canon(user_id), NULL)), coalesce(sum(CASE WHEN (event = '$pageview' AND regexp(pathname, {p1:String})) THEN 1 ELSE 0 END), 0) FROM ket.events WHERE env_id = {env:UUID} AND ts >= (cast(date_trunc(from_millisecond(cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT) - (cast(unix_timestamp((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))) * 1000 AS BIGINT) - cast(unix_timestamp((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) * 1000 AS BIGINT))), 'hour') AS DATETIME(3))) AND ts < ((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))) AND ((event = {p0:String}) OR (event = '$pageview' AND regexp(pathname, {p1:String}))) AND is_bot = 0 AND (browser = {p2:String}) AND starts_with(pathname, {p3:String})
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
