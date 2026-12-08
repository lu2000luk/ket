WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts,
     toTimeZone(toDateTime64(toDate({p0:String}), 3, {tz:String}), 'UTC') AS from_ts,
     least(toTimeZone(addDays(toDateTime64(toDate({p1:String}), 3, {tz:String}), 1), 'UTC'), now_ts + toIntervalMillisecond(1)) AS to_ts,
     CAST(timezone({tz:String}, date_trunc('day', timezone({tz:String}, CAST(from_ts AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP) AS from_fill,
     toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill
SELECT path, len, conversions, amount, med, total
FROM (
  SELECT path, len, conversions, amount, med, sum(conversions) OVER () AS total
  FROM (
    SELECT path, len, count() AS conversions, sum(val) AS amount, quantileExact(0.5)(secs) AS med
    FROM (
      SELECT cid, any(val) AS val, sum(keep) AS len,
             max(if(ok = 1, date_diff('second', st, ts), 0)) AS secs,
             arrayStringConcat(arraySort(groupArray(if(keep = 1, concat(toString(1000 + rn), regexp_replace(dim, '\n', ' ', 'g')), NULL))), '\n') AS path
      FROM (
        SELECT cid, val, ts, st, ok, dim, rn, if(ok = 1 AND (rn = 1 OR dim != pd), 1, 0) AS keep
        FROM (
          SELECT cid, val, ts, st, ok, dim, row_number() OVER (PARTITION BY cid ORDER BY ok DESC, st, dim) AS rn,
                 lagInFrame(dim, 1, '') OVER (PARTITION BY cid ORDER BY ok DESC, st, dim ROWS BETWEEN 1 PRECEDING AND CURRENT ROW) AS pd
          FROM (
            SELECT c.cid AS cid, c.val AS val, c.ts AS ts, t.st AS st, splitByChar('\t', t.tv)[1] AS dim,
                   if(t.st <= c.ts AND t.st >= addDays(c.ts, -30), 1, 0) AS ok
            FROM (SELECT * FROM (SELECT *, row_number() OVER (PARTITION BY g, if(u = toUUID('ffffffff-ffff-ffff-ffff-ffffffffffff'), cid, toString(u)) ORDER BY ts DESC, cid DESC) AS cap_rn FROM (SELECT * FROM (SELECT concat('0:', toString(arg_min(uuid, ets))) AS cid, 0 AS g, u,
         min(ets) AS ts, arg_min(ev, ets) AS val, '' AS own
  FROM (SELECT uuid, ket_canon(user_id) AS u, ts AS ets, toFloat64(coalesce(ifNotFinite(toFloat64OrNull(toString(properties.`revenue`)), NULL), 0) * 1.0) AS ev FROM ket.events
        WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < to_ts AND event = {p2:String} AND is_bot = 0)
  GROUP BY u) WHERE own = '')) WHERE cap_rn <= 500) AS c
            LEFT JOIN (SELECT * FROM (SELECT *, row_number() OVER (PARTITION BY u ORDER BY st DESC, tv) AS cap_rn FROM (SELECT * FROM (SELECT s.u AS u, s.st AS st, s.chan AS chan,
         concat(s.chan, '\t', s.d_cmp, '\t', s.d_src, '\t', s.d_med, '\t', s.d_cnt, '\t', s.d_trm, '\t',
                s.d_click, '\t', coalesce(x.uid, '')) AS tv
      FROM (
        SELECT session_id AS sid, ket_canon(any(user_id)) AS u, min(start_ts) AS st, max(is_bot) AS bot,
               arg_min(referring_domain, referring_domain__k) AS d_ref, arg_min(utm_source, utm_source__k) AS d_src, arg_min(utm_medium, utm_medium__k) AS d_med,
               arg_min(utm_campaign, utm_campaign__k) AS d_cmp, arg_min(utm_content, utm_content__k) AS d_cnt, arg_min(utm_term, utm_term__k) AS d_trm,
               arg_min(click_id, click_id__k) AS d_click, multiIf((d_ref = '' AND d_src = '' AND d_med = '' AND d_click = ''), 'Direct', ((has(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) AND match(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')), 'Paid Shopping', (has(['gclid', 'gbraid', 'wbraid', 'msclkid'], d_click) OR ((has(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) AND match(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$'))), 'Paid Search', (has(['ttclid', 'li_fat_id', 'twclid'], d_click) OR ((has(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) AND match(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$'))), 'Paid Social', ((has(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) AND match(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')), 'Paid Video', (has(['display', 'banner', 'expandable', 'interstitial', 'cpm'], lower(d_med))), 'Display', (match(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')), 'Paid Other', ((has(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]))), 'Organic Shopping', ((has(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) OR has(['social', 'social-network', 'social-media', 'sm', 'social_network', 'social_media'], lower(d_med)) OR d_click = 'fbclid'), 'Organic Social', ((has(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) OR match(lower(d_med), 'video')), 'Organic Video', (has(['chatgpt.com', 'chat.openai.com', 'perplexity.ai', 'gemini.google.com', 'claude.ai', 'copilot.microsoft.com', 'deepseek.com', 'meta.ai', 'grok.com', 'you.com', 'phind.com'], replaceRegexpOne(lower(d_ref), '^www[.]', '')) OR has(['chatgpt.com', 'chat.openai.com', 'perplexity.ai', 'gemini.google.com', 'claude.ai', 'copilot.microsoft.com', 'deepseek.com', 'meta.ai', 'grok.com', 'you.com', 'phind.com'], replaceRegexpOne(lower(d_src), '^www[.]', '')) OR has(['chatgpt', 'openai', 'perplexity', 'claude', 'gemini', 'copilot', 'deepseek', 'grok', 'phind'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])), 'AI Assistant', ((has(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) OR lower(d_med) = 'organic'), 'Organic Search', ((has(['email', 'e-mail', 'mail', 'newsletter', 'gmail', 'outlook'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['email', 'e-mail', 'mail', 'newsletter', 'gmail', 'outlook'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) OR has(['email', 'e-mail', 'e_mail', 'newsletter'], lower(d_med))), 'Email', (lower(d_med) = 'affiliate'), 'Affiliate', (lower(d_src) = 'sms' OR lower(d_med) = 'sms'), 'SMS', (endsWith(lower(d_med), 'push') OR match(lower(d_med), 'mobile|notification')), 'Push', (d_ref != '' OR has(['referral', 'app', 'link'], lower(d_med))), 'Referral', 'Unknown') AS chan
          FROM ket.sessions
          WHERE env_id = {env:UUID} AND session_id IN (SELECT session_id FROM ket.events
      WHERE env_id = {env:UUID} AND ts >= addDays(from_ts, -30) AND ts < to_ts
        AND session_id != toUUID('00000000-0000-0000-0000-000000000000') AND ket_canon(user_id) IN (SELECT u FROM (SELECT * FROM (SELECT concat('0:', toString(arg_min(uuid, ets))) AS cid, 0 AS g, u,
         min(ets) AS ts, arg_min(ev, ets) AS val, '' AS own
  FROM (SELECT uuid, ket_canon(user_id) AS u, ts AS ets, toFloat64(coalesce(ifNotFinite(toFloat64OrNull(toString(properties.`revenue`)), NULL), 0) * 1.0) AS ev FROM ket.events
        WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < to_ts AND event = {p2:String} AND is_bot = 0)
  GROUP BY u) WHERE own = '')))
          GROUP BY session_id
          HAVING bot = 0
      ) AS s
      LEFT JOIN (SELECT session_id AS sid,
             arg_min(toString(properties.`$utm_id`), ts) FILTER (WHERE properties.`$utm_id` IS NOT NULL) AS uid
          FROM ket.events
          WHERE env_id = {env:UUID} AND session_id IN (SELECT session_id FROM ket.events
      WHERE env_id = {env:UUID} AND ts >= addDays(from_ts, -30) AND ts < to_ts
        AND session_id != toUUID('00000000-0000-0000-0000-000000000000') AND ket_canon(user_id) IN (SELECT u FROM (SELECT * FROM (SELECT concat('0:', toString(arg_min(uuid, ets))) AS cid, 0 AS g, u,
         min(ets) AS ts, arg_min(ev, ets) AS val, '' AS own
  FROM (SELECT uuid, ket_canon(user_id) AS u, ts AS ets, toFloat64(coalesce(ifNotFinite(toFloat64OrNull(toString(properties.`revenue`)), NULL), 0) * 1.0) AS ev FROM ket.events
        WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < to_ts AND event = {p2:String} AND is_bot = 0)
  GROUP BY u) WHERE own = ''))) AND properties.`$utm_id` IS NOT NULL
          GROUP BY session_id) AS x ON x.sid = s.sid) WHERE chan != 'Direct')) WHERE cap_rn <= 500) AS t
              ON t.u = c.u
          )
        )
      )
      GROUP BY cid
    )
    WHERE len > 0
    GROUP BY path, len
  )
)
WHERE (len = 1 OR len = 2 OR len = 3 OR len = 4 OR len >= 5)
ORDER BY conversions DESC, amount DESC, path
LIMIT 100

-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1777766400000
-- p0 = "2026-05-01"
-- p1 = "2026-05-02"
-- p2 = "purchase"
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
-- setting log_comment = "{\"op\":\"attribution.compare\",\"env_id\":\"00000000-0000-0000-0000-0000000000e1\"}"

-- next statement
WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts,
     toTimeZone(toDateTime64(toDate({p0:String}), 3, {tz:String}), 'UTC') AS from_ts,
     least(toTimeZone(addDays(toDateTime64(toDate({p1:String}), 3, {tz:String}), 1), 'UTC'), now_ts + toIntervalMillisecond(1)) AS to_ts,
     CAST(timezone({tz:String}, date_trunc('day', timezone({tz:String}, CAST(from_ts AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP) AS from_fill,
     toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill
SELECT sum(cx) AS conversions, sum(tx) AS touchpoints
FROM (
  SELECT greatest(count(), 500) - 500 AS cx, 0 AS tx FROM (SELECT concat('0:', toString(arg_min(uuid, ets))) AS cid, 0 AS g, u,
         min(ets) AS ts, arg_min(ev, ets) AS val, '' AS own
  FROM (SELECT uuid, ket_canon(user_id) AS u, ts AS ets, toFloat64(coalesce(ifNotFinite(toFloat64OrNull(toString(properties.`revenue`)), NULL), 0) * 1.0) AS ev FROM ket.events
        WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < to_ts AND event = {p2:String} AND is_bot = 0)
  GROUP BY u) GROUP BY g, if(u = toUUID('ffffffff-ffff-ffff-ffff-ffffffffffff'), cid, toString(u))
  UNION ALL
  SELECT 0 AS cx, greatest(count(), 500) - 500 AS tx FROM (SELECT * FROM (SELECT s.u AS u, s.st AS st, s.chan AS chan,
         concat(s.chan, '\t', s.d_cmp, '\t', s.d_src, '\t', s.d_med, '\t', s.d_cnt, '\t', s.d_trm, '\t',
                s.d_click, '\t', coalesce(x.uid, '')) AS tv
      FROM (
        SELECT session_id AS sid, ket_canon(any(user_id)) AS u, min(start_ts) AS st, max(is_bot) AS bot,
               arg_min(referring_domain, referring_domain__k) AS d_ref, arg_min(utm_source, utm_source__k) AS d_src, arg_min(utm_medium, utm_medium__k) AS d_med,
               arg_min(utm_campaign, utm_campaign__k) AS d_cmp, arg_min(utm_content, utm_content__k) AS d_cnt, arg_min(utm_term, utm_term__k) AS d_trm,
               arg_min(click_id, click_id__k) AS d_click, multiIf((d_ref = '' AND d_src = '' AND d_med = '' AND d_click = ''), 'Direct', ((has(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) AND match(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')), 'Paid Shopping', (has(['gclid', 'gbraid', 'wbraid', 'msclkid'], d_click) OR ((has(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) AND match(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$'))), 'Paid Search', (has(['ttclid', 'li_fat_id', 'twclid'], d_click) OR ((has(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) AND match(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$'))), 'Paid Social', ((has(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) AND match(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')), 'Paid Video', (has(['display', 'banner', 'expandable', 'interstitial', 'cpm'], lower(d_med))), 'Display', (match(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')), 'Paid Other', ((has(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]))), 'Organic Shopping', ((has(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) OR has(['social', 'social-network', 'social-media', 'sm', 'social_network', 'social_media'], lower(d_med)) OR d_click = 'fbclid'), 'Organic Social', ((has(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) OR match(lower(d_med), 'video')), 'Organic Video', (has(['chatgpt.com', 'chat.openai.com', 'perplexity.ai', 'gemini.google.com', 'claude.ai', 'copilot.microsoft.com', 'deepseek.com', 'meta.ai', 'grok.com', 'you.com', 'phind.com'], replaceRegexpOne(lower(d_ref), '^www[.]', '')) OR has(['chatgpt.com', 'chat.openai.com', 'perplexity.ai', 'gemini.google.com', 'claude.ai', 'copilot.microsoft.com', 'deepseek.com', 'meta.ai', 'grok.com', 'you.com', 'phind.com'], replaceRegexpOne(lower(d_src), '^www[.]', '')) OR has(['chatgpt', 'openai', 'perplexity', 'claude', 'gemini', 'copilot', 'deepseek', 'grok', 'phind'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])), 'AI Assistant', ((has(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) OR lower(d_med) = 'organic'), 'Organic Search', ((has(['email', 'e-mail', 'mail', 'newsletter', 'gmail', 'outlook'], splitByChar('.', replaceRegexpOne(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]) OR has(['email', 'e-mail', 'mail', 'newsletter', 'gmail', 'outlook'], splitByChar('.', replaceRegexpOne(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1])) OR has(['email', 'e-mail', 'e_mail', 'newsletter'], lower(d_med))), 'Email', (lower(d_med) = 'affiliate'), 'Affiliate', (lower(d_src) = 'sms' OR lower(d_med) = 'sms'), 'SMS', (endsWith(lower(d_med), 'push') OR match(lower(d_med), 'mobile|notification')), 'Push', (d_ref != '' OR has(['referral', 'app', 'link'], lower(d_med))), 'Referral', 'Unknown') AS chan
          FROM ket.sessions
          WHERE env_id = {env:UUID} AND session_id IN (SELECT session_id FROM ket.events
      WHERE env_id = {env:UUID} AND ts >= addDays(from_ts, -30) AND ts < to_ts
        AND session_id != toUUID('00000000-0000-0000-0000-000000000000') AND ket_canon(user_id) IN (SELECT u FROM (SELECT concat('0:', toString(arg_min(uuid, ets))) AS cid, 0 AS g, u,
         min(ets) AS ts, arg_min(ev, ets) AS val, '' AS own
  FROM (SELECT uuid, ket_canon(user_id) AS u, ts AS ets, toFloat64(coalesce(ifNotFinite(toFloat64OrNull(toString(properties.`revenue`)), NULL), 0) * 1.0) AS ev FROM ket.events
        WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < to_ts AND event = {p2:String} AND is_bot = 0)
  GROUP BY u)))
          GROUP BY session_id
          HAVING bot = 0
      ) AS s
      LEFT JOIN (SELECT session_id AS sid,
             arg_min(toString(properties.`$utm_id`), ts) FILTER (WHERE properties.`$utm_id` IS NOT NULL) AS uid
          FROM ket.events
          WHERE env_id = {env:UUID} AND session_id IN (SELECT session_id FROM ket.events
      WHERE env_id = {env:UUID} AND ts >= addDays(from_ts, -30) AND ts < to_ts
        AND session_id != toUUID('00000000-0000-0000-0000-000000000000') AND ket_canon(user_id) IN (SELECT u FROM (SELECT concat('0:', toString(arg_min(uuid, ets))) AS cid, 0 AS g, u,
         min(ets) AS ts, arg_min(ev, ets) AS val, '' AS own
  FROM (SELECT uuid, ket_canon(user_id) AS u, ts AS ets, toFloat64(coalesce(ifNotFinite(toFloat64OrNull(toString(properties.`revenue`)), NULL), 0) * 1.0) AS ev FROM ket.events
        WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < to_ts AND event = {p2:String} AND is_bot = 0)
  GROUP BY u))) AND properties.`$utm_id` IS NOT NULL
          GROUP BY session_id) AS x ON x.sid = s.sid) WHERE chan != 'Direct') GROUP BY u
)

-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1777766400000
-- p0 = "2026-05-01"
-- p1 = "2026-05-02"
-- p2 = "purchase"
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
-- setting log_comment = "{\"op\":\"attribution.compare\",\"env_id\":\"00000000-0000-0000-0000-0000000000e1\"}"
