-- no Doris equivalent: ket_canon
SELECT model, un, dim, sum(credit) AS conversions, sum(credit * val) AS amount
FROM (SELECT model, credit, val, if(touch = 'Direct', 1, 0) AS un,
         if(touch = 'Direct', '', split_by_string(touch, '\t')[1]) AS dim
      FROM (SELECT *, if(own != '' AND split_by_string(own, '\t')[1] != 'Direct', own, mtouch) AS touch FROM (SELECT cid, u, ts, val, own, struct_element(m, 1) AS model, struct_element(m, 2) AS mtouch, struct_element(m, 3) AS credit
  FROM (
    SELECT *, sum(ok) OVER (PARTITION BY cid) AS n, sum(okd) OVER (PARTITION BY cid) AS nd,
           sum(w) OVER (PARTITION BY cid) AS ws,
           row_number() OVER (PARTITION BY cid ORDER BY ok DESC, st, tv) AS rk,
           row_number() OVER (PARTITION BY cid ORDER BY okd DESC, st DESC, tv) AS rkd
      FROM (
        SELECT c.cid AS cid, c.u AS u, c.ts AS ts, c.val AS val, c.own AS own,
               t.tv AS tv, t.st AS st, if(t.st <= c.ts AND t.st >= days_add(c.ts, -30), 1, 0) AS ok,
               if(t.st <= c.ts AND t.st >= days_add(c.ts, -30) AND t.chan != 'Direct', 1, 0) AS okd,
               if(t.st <= c.ts AND t.st >= days_add(c.ts, -30), pow(2, -(timestampdiff(SECOND, t.st, c.ts)) / 604800.0), 0) AS w
          FROM (SELECT * FROM (SELECT *, row_number() OVER (PARTITION BY g, if(u = 'ffffffff-ffff-ffff-ffff-ffffffffffff', cid, cast(u AS STRING)) ORDER BY ts DESC, cid DESC) AS cap_rn FROM (SELECT concat('0:', cast(min_by(uuid, ets) AS STRING)) AS cid, 0 AS g, u,
         min(ets) AS ts, min_by(ev, ets) AS val, '' AS own
  FROM (SELECT uuid, ket_canon(user_id) AS u, ts AS ets, cast(ifnull(ifnull(cast(cast(properties['revenue'] AS STRING) AS DOUBLE), NULL), 0) * 1.0 AS DOUBLE) AS ev FROM ket.events
        WHERE env_id = {env:UUID} AND ts >= (convert_tz(cast(to_date({p0:String}) AS DATETIME(3)), {tz:String}, 'UTC')) AND ts < (least(convert_tz(days_add(convert_tz(convert_tz(cast(to_date({p1:String}) AS DATETIME(3)), {tz:String}, 'UTC'), 'UTC', {tz:String}), 1), {tz:String}, 'UTC'), (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) AND event = {p2:String} AND is_bot = 0) AS _ket_d1
  GROUP BY u) AS _ket_d2) AS _ket_d3 WHERE cap_rn <= 500) AS c
          LEFT JOIN (SELECT * FROM (SELECT *, row_number() OVER (PARTITION BY u ORDER BY st DESC, tv) AS cap_rn FROM (SELECT * FROM (SELECT s.u AS u, s.st AS st, s.chan AS chan,
         concat(s.chan, '\t', s.d_cmp, '\t', s.d_src, '\t', s.d_med, '\t', s.d_cnt, '\t', s.d_trm, '\t', s.d_click, '\t', coalesce(x.uid, '')) AS tv
      FROM (
        SELECT session_id AS sid, ket_canon(any_value(user_id)) AS u, min(start_ts) AS st, max(is_bot) AS bot,
               min_by_merge(referring_domain) AS d_ref, min_by_merge(utm_source) AS d_src, min_by_merge(utm_medium) AS d_med,
               min_by_merge(utm_campaign) AS d_cmp, min_by_merge(utm_content) AS d_cnt, min_by_merge(utm_term) AS d_trm,
               min_by_merge(click_id) AS d_click, CASE WHEN (d_ref = '' AND d_src = '' AND d_med = '' AND d_click = '') THEN 'Direct' WHEN ((array_contains(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) AND regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')) THEN 'Paid Shopping' WHEN (array_contains(['gclid', 'gbraid', 'wbraid', 'msclkid'], d_click) OR ((array_contains(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) AND regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$'))) THEN 'Paid Search' WHEN (array_contains(['ttclid', 'li_fat_id', 'twclid'], d_click) OR ((array_contains(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) AND regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$'))) THEN 'Paid Social' WHEN ((array_contains(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) AND regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')) THEN 'Paid Video' WHEN (array_contains(['display', 'banner', 'expandable', 'interstitial', 'cpm'], lower(d_med))) THEN 'Display' WHEN (regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')) THEN 'Paid Other' WHEN ((array_contains(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]))) THEN 'Organic Shopping' WHEN ((array_contains(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) OR array_contains(['social', 'social-network', 'social-media', 'sm', 'social_network', 'social_media'], lower(d_med)) OR d_click = 'fbclid') THEN 'Organic Social' WHEN ((array_contains(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) OR regexp(lower(d_med), 'video')) THEN 'Organic Video' WHEN (array_contains(['chatgpt.com', 'chat.openai.com', 'perplexity.ai', 'gemini.google.com', 'claude.ai', 'copilot.microsoft.com', 'deepseek.com', 'meta.ai', 'grok.com', 'you.com', 'phind.com'], regexp_replace_one(lower(d_ref), '^www[.]', '')) OR array_contains(['chatgpt.com', 'chat.openai.com', 'perplexity.ai', 'gemini.google.com', 'claude.ai', 'copilot.microsoft.com', 'deepseek.com', 'meta.ai', 'grok.com', 'you.com', 'phind.com'], regexp_replace_one(lower(d_src), '^www[.]', '')) OR array_contains(['chatgpt', 'openai', 'perplexity', 'claude', 'gemini', 'copilot', 'deepseek', 'grok', 'phind'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) THEN 'AI Assistant' WHEN ((array_contains(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) OR lower(d_med) = 'organic') THEN 'Organic Search' WHEN ((array_contains(['email', 'e-mail', 'mail', 'newsletter', 'gmail', 'outlook'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['email', 'e-mail', 'mail', 'newsletter', 'gmail', 'outlook'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) OR array_contains(['email', 'e-mail', 'e_mail', 'newsletter'], lower(d_med))) THEN 'Email' WHEN (lower(d_med) = 'affiliate') THEN 'Affiliate' WHEN (lower(d_src) = 'sms' OR lower(d_med) = 'sms') THEN 'SMS' WHEN (ends_with(lower(d_med), 'push') OR regexp(lower(d_med), 'mobile|notification')) THEN 'Push' WHEN (d_ref != '' OR array_contains(['referral', 'app', 'link'], lower(d_med))) THEN 'Referral' ELSE 'Unknown' END AS chan
          FROM ket.sessions
          WHERE env_id = {env:UUID} AND session_id IN (SELECT session_id FROM ket.events
      WHERE env_id = {env:UUID} AND ts >= days_add((convert_tz(cast(to_date({p0:String}) AS DATETIME(3)), {tz:String}, 'UTC')), -30) AND ts < (least(convert_tz(days_add(convert_tz(convert_tz(cast(to_date({p1:String}) AS DATETIME(3)), {tz:String}, 'UTC'), 'UTC', {tz:String}), 1), {tz:String}, 'UTC'), (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))
        AND session_id != '00000000-0000-0000-0000-000000000000' AND ket_canon(user_id) IN (SELECT u FROM (SELECT concat('0:', cast(min_by(uuid, ets) AS STRING)) AS cid, 0 AS g, u,
         min(ets) AS ts, min_by(ev, ets) AS val, '' AS own
  FROM (SELECT uuid, ket_canon(user_id) AS u, ts AS ets, cast(ifnull(ifnull(cast(cast(properties['revenue'] AS STRING) AS DOUBLE), NULL), 0) * 1.0 AS DOUBLE) AS ev FROM ket.events
        WHERE env_id = {env:UUID} AND ts >= (convert_tz(cast(to_date({p0:String}) AS DATETIME(3)), {tz:String}, 'UTC')) AND ts < (least(convert_tz(days_add(convert_tz(convert_tz(cast(to_date({p1:String}) AS DATETIME(3)), {tz:String}, 'UTC'), 'UTC', {tz:String}), 1), {tz:String}, 'UTC'), (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) AND event = {p2:String} AND is_bot = 0) AS _ket_d4
  GROUP BY u) AS _ket_d5))
          GROUP BY session_id
          HAVING bot = 0
      ) AS s
      LEFT JOIN (SELECT session_id AS sid,
             min_by(if(properties['$utm_id'] IS NOT NULL, cast(properties['$utm_id'] AS STRING), NULL), if(properties['$utm_id'] IS NOT NULL, ts, NULL)) AS uid
          FROM ket.events
          WHERE env_id = {env:UUID} AND session_id IN (SELECT session_id FROM ket.events
      WHERE env_id = {env:UUID} AND ts >= days_add((convert_tz(cast(to_date({p0:String}) AS DATETIME(3)), {tz:String}, 'UTC')), -30) AND ts < (least(convert_tz(days_add(convert_tz(convert_tz(cast(to_date({p1:String}) AS DATETIME(3)), {tz:String}, 'UTC'), 'UTC', {tz:String}), 1), {tz:String}, 'UTC'), (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))
        AND session_id != '00000000-0000-0000-0000-000000000000' AND ket_canon(user_id) IN (SELECT u FROM (SELECT concat('0:', cast(min_by(uuid, ets) AS STRING)) AS cid, 0 AS g, u,
         min(ets) AS ts, min_by(ev, ets) AS val, '' AS own
  FROM (SELECT uuid, ket_canon(user_id) AS u, ts AS ets, cast(ifnull(ifnull(cast(cast(properties['revenue'] AS STRING) AS DOUBLE), NULL), 0) * 1.0 AS DOUBLE) AS ev FROM ket.events
        WHERE env_id = {env:UUID} AND ts >= (convert_tz(cast(to_date({p0:String}) AS DATETIME(3)), {tz:String}, 'UTC')) AND ts < (least(convert_tz(days_add(convert_tz(convert_tz(cast(to_date({p1:String}) AS DATETIME(3)), {tz:String}, 'UTC'), 'UTC', {tz:String}), 1), {tz:String}, 'UTC'), (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) AND event = {p2:String} AND is_bot = 0) AS _ket_d6
  GROUP BY u) AS _ket_d7)) AND properties['$utm_id'] IS NOT NULL
          GROUP BY session_id) AS x ON x.sid = s.sid) AS _ket_d8 WHERE chan != 'Direct') AS _ket_d9) AS _ket_d10 WHERE cap_rn <= 500) AS t ON t.u = c.u
      ) AS _ket_d11
  ) AS _ket_d12
  LATERAL VIEW explode([struct('first_touch', if(n > 0, tv, 'Direct'), cast(if(rk = 1, 1, 0) AS DOUBLE)), struct('last_touch', if(n > 0, tv, 'Direct'), cast(if(rk = greatest(n, 1), 1, 0) AS DOUBLE)), struct('last_non_direct', if(nd > 0, tv, 'Direct'), cast(if(nd > 0, if(rkd = 1, 1, 0), if(rk = 1, 1, 0)) AS DOUBLE)), struct('linear', if(n > 0, tv, 'Direct'), cast(if(n = 0, if(rk = 1, 1, 0), ok / n) AS DOUBLE)), struct('time_decay', if(n > 0, tv, 'Direct'), cast(if(n = 0, if(rk = 1, 1, 0), w / ws) AS DOUBLE)), struct('position_based', if(n > 0, tv, 'Direct'), cast(if(n = 0, if(rk = 1, 1, 0), ok * CASE WHEN n = 1 THEN 1 WHEN n = 2 THEN 0.5 WHEN rk = 1 OR rk = n THEN 0.4 ELSE 0.2 / greatest(n - 2.0, 1.0) END) AS DOUBLE))]) t_m AS m
  WHERE struct_element(m, 3) > 0) AS _ket_d13) AS _ket_d14) AS _ket_d15
GROUP BY model, un, dim
ORDER BY model, un, conversions DESC, dim
LIMIT 50001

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
-- no Doris equivalent: ket_canon
SELECT dim, count(DISTINCT if(u != 'ffffffff-ffff-ffff-ffff-ffffffffffff', u, NULL)) AS users, count(DISTINCT cid) AS convs
FROM (SELECT model, u, cid, if(touch = 'Direct', 1, 0) AS un,
         if(touch = 'Direct', '', split_by_string(touch, '\t')[1]) AS dim
      FROM (SELECT *, if(own != '' AND split_by_string(own, '\t')[1] != 'Direct', own, mtouch) AS touch FROM (SELECT cid, u, ts, own, struct_element(m, 1) AS model, struct_element(m, 2) AS mtouch, struct_element(m, 3) AS credit
  FROM (
    SELECT *, sum(ok) OVER (PARTITION BY cid) AS n, sum(okd) OVER (PARTITION BY cid) AS nd,
           sum(w) OVER (PARTITION BY cid) AS ws,
           row_number() OVER (PARTITION BY cid ORDER BY ok DESC, st, tv) AS rk,
           row_number() OVER (PARTITION BY cid ORDER BY okd DESC, st DESC, tv) AS rkd
      FROM (
        SELECT c.cid AS cid, c.u AS u, c.ts AS ts, c.own AS own,
               t.tv AS tv, t.st AS st, if(t.st <= c.ts AND t.st >= days_add(c.ts, -30), 1, 0) AS ok,
               if(t.st <= c.ts AND t.st >= days_add(c.ts, -30) AND t.chan != 'Direct', 1, 0) AS okd,
               if(t.st <= c.ts AND t.st >= days_add(c.ts, -30), pow(2, -(timestampdiff(SECOND, t.st, c.ts)) / 604800.0), 0) AS w
          FROM (SELECT * FROM (SELECT *, row_number() OVER (PARTITION BY g, if(u = 'ffffffff-ffff-ffff-ffff-ffffffffffff', cid, cast(u AS STRING)) ORDER BY ts DESC, cid DESC) AS cap_rn FROM (SELECT concat('0:', cast(min_by(uuid, ets) AS STRING)) AS cid, 0 AS g, u,
         min(ets) AS ts, min_by(ev, ets) AS val, '' AS own
  FROM (SELECT uuid, ket_canon(user_id) AS u, ts AS ets, cast(ifnull(ifnull(cast(cast(properties['revenue'] AS STRING) AS DOUBLE), NULL), 0) * 1.0 AS DOUBLE) AS ev FROM ket.events
        WHERE env_id = {env:UUID} AND ts >= (convert_tz(cast(to_date({p0:String}) AS DATETIME(3)), {tz:String}, 'UTC')) AND ts < (least(convert_tz(days_add(convert_tz(convert_tz(cast(to_date({p1:String}) AS DATETIME(3)), {tz:String}, 'UTC'), 'UTC', {tz:String}), 1), {tz:String}, 'UTC'), (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) AND event = {p2:String} AND is_bot = 0) AS _ket_d1
  GROUP BY u) AS _ket_d2) AS _ket_d3 WHERE cap_rn <= 500) AS c
          LEFT JOIN (SELECT * FROM (SELECT *, row_number() OVER (PARTITION BY u ORDER BY st DESC, tv) AS cap_rn FROM (SELECT * FROM (SELECT s.u AS u, s.st AS st, s.chan AS chan,
         concat(s.chan, '\t', s.d_cmp, '\t', s.d_src, '\t', s.d_med, '\t', s.d_cnt, '\t', s.d_trm, '\t', s.d_click, '\t', coalesce(x.uid, '')) AS tv
      FROM (
        SELECT session_id AS sid, ket_canon(any_value(user_id)) AS u, min(start_ts) AS st, max(is_bot) AS bot,
               min_by_merge(referring_domain) AS d_ref, min_by_merge(utm_source) AS d_src, min_by_merge(utm_medium) AS d_med,
               min_by_merge(utm_campaign) AS d_cmp, min_by_merge(utm_content) AS d_cnt, min_by_merge(utm_term) AS d_trm,
               min_by_merge(click_id) AS d_click, CASE WHEN (d_ref = '' AND d_src = '' AND d_med = '' AND d_click = '') THEN 'Direct' WHEN ((array_contains(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) AND regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')) THEN 'Paid Shopping' WHEN (array_contains(['gclid', 'gbraid', 'wbraid', 'msclkid'], d_click) OR ((array_contains(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) AND regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$'))) THEN 'Paid Search' WHEN (array_contains(['ttclid', 'li_fat_id', 'twclid'], d_click) OR ((array_contains(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) AND regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$'))) THEN 'Paid Social' WHEN ((array_contains(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) AND regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')) THEN 'Paid Video' WHEN (array_contains(['display', 'banner', 'expandable', 'interstitial', 'cpm'], lower(d_med))) THEN 'Display' WHEN (regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')) THEN 'Paid Other' WHEN ((array_contains(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]))) THEN 'Organic Shopping' WHEN ((array_contains(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) OR array_contains(['social', 'social-network', 'social-media', 'sm', 'social_network', 'social_media'], lower(d_med)) OR d_click = 'fbclid') THEN 'Organic Social' WHEN ((array_contains(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) OR regexp(lower(d_med), 'video')) THEN 'Organic Video' WHEN (array_contains(['chatgpt.com', 'chat.openai.com', 'perplexity.ai', 'gemini.google.com', 'claude.ai', 'copilot.microsoft.com', 'deepseek.com', 'meta.ai', 'grok.com', 'you.com', 'phind.com'], regexp_replace_one(lower(d_ref), '^www[.]', '')) OR array_contains(['chatgpt.com', 'chat.openai.com', 'perplexity.ai', 'gemini.google.com', 'claude.ai', 'copilot.microsoft.com', 'deepseek.com', 'meta.ai', 'grok.com', 'you.com', 'phind.com'], regexp_replace_one(lower(d_src), '^www[.]', '')) OR array_contains(['chatgpt', 'openai', 'perplexity', 'claude', 'gemini', 'copilot', 'deepseek', 'grok', 'phind'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) THEN 'AI Assistant' WHEN ((array_contains(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) OR lower(d_med) = 'organic') THEN 'Organic Search' WHEN ((array_contains(['email', 'e-mail', 'mail', 'newsletter', 'gmail', 'outlook'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['email', 'e-mail', 'mail', 'newsletter', 'gmail', 'outlook'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) OR array_contains(['email', 'e-mail', 'e_mail', 'newsletter'], lower(d_med))) THEN 'Email' WHEN (lower(d_med) = 'affiliate') THEN 'Affiliate' WHEN (lower(d_src) = 'sms' OR lower(d_med) = 'sms') THEN 'SMS' WHEN (ends_with(lower(d_med), 'push') OR regexp(lower(d_med), 'mobile|notification')) THEN 'Push' WHEN (d_ref != '' OR array_contains(['referral', 'app', 'link'], lower(d_med))) THEN 'Referral' ELSE 'Unknown' END AS chan
          FROM ket.sessions
          WHERE env_id = {env:UUID} AND session_id IN (SELECT session_id FROM ket.events
      WHERE env_id = {env:UUID} AND ts >= days_add((convert_tz(cast(to_date({p0:String}) AS DATETIME(3)), {tz:String}, 'UTC')), -30) AND ts < (least(convert_tz(days_add(convert_tz(convert_tz(cast(to_date({p1:String}) AS DATETIME(3)), {tz:String}, 'UTC'), 'UTC', {tz:String}), 1), {tz:String}, 'UTC'), (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))
        AND session_id != '00000000-0000-0000-0000-000000000000' AND ket_canon(user_id) IN (SELECT u FROM (SELECT concat('0:', cast(min_by(uuid, ets) AS STRING)) AS cid, 0 AS g, u,
         min(ets) AS ts, min_by(ev, ets) AS val, '' AS own
  FROM (SELECT uuid, ket_canon(user_id) AS u, ts AS ets, cast(ifnull(ifnull(cast(cast(properties['revenue'] AS STRING) AS DOUBLE), NULL), 0) * 1.0 AS DOUBLE) AS ev FROM ket.events
        WHERE env_id = {env:UUID} AND ts >= (convert_tz(cast(to_date({p0:String}) AS DATETIME(3)), {tz:String}, 'UTC')) AND ts < (least(convert_tz(days_add(convert_tz(convert_tz(cast(to_date({p1:String}) AS DATETIME(3)), {tz:String}, 'UTC'), 'UTC', {tz:String}), 1), {tz:String}, 'UTC'), (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) AND event = {p2:String} AND is_bot = 0) AS _ket_d4
  GROUP BY u) AS _ket_d5))
          GROUP BY session_id
          HAVING bot = 0
      ) AS s
      LEFT JOIN (SELECT session_id AS sid,
             min_by(if(properties['$utm_id'] IS NOT NULL, cast(properties['$utm_id'] AS STRING), NULL), if(properties['$utm_id'] IS NOT NULL, ts, NULL)) AS uid
          FROM ket.events
          WHERE env_id = {env:UUID} AND session_id IN (SELECT session_id FROM ket.events
      WHERE env_id = {env:UUID} AND ts >= days_add((convert_tz(cast(to_date({p0:String}) AS DATETIME(3)), {tz:String}, 'UTC')), -30) AND ts < (least(convert_tz(days_add(convert_tz(convert_tz(cast(to_date({p1:String}) AS DATETIME(3)), {tz:String}, 'UTC'), 'UTC', {tz:String}), 1), {tz:String}, 'UTC'), (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))
        AND session_id != '00000000-0000-0000-0000-000000000000' AND ket_canon(user_id) IN (SELECT u FROM (SELECT concat('0:', cast(min_by(uuid, ets) AS STRING)) AS cid, 0 AS g, u,
         min(ets) AS ts, min_by(ev, ets) AS val, '' AS own
  FROM (SELECT uuid, ket_canon(user_id) AS u, ts AS ets, cast(ifnull(ifnull(cast(cast(properties['revenue'] AS STRING) AS DOUBLE), NULL), 0) * 1.0 AS DOUBLE) AS ev FROM ket.events
        WHERE env_id = {env:UUID} AND ts >= (convert_tz(cast(to_date({p0:String}) AS DATETIME(3)), {tz:String}, 'UTC')) AND ts < (least(convert_tz(days_add(convert_tz(convert_tz(cast(to_date({p1:String}) AS DATETIME(3)), {tz:String}, 'UTC'), 'UTC', {tz:String}), 1), {tz:String}, 'UTC'), (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) AND event = {p2:String} AND is_bot = 0) AS _ket_d6
  GROUP BY u) AS _ket_d7)) AND properties['$utm_id'] IS NOT NULL
          GROUP BY session_id) AS x ON x.sid = s.sid) AS _ket_d8 WHERE chan != 'Direct') AS _ket_d9) AS _ket_d10 WHERE cap_rn <= 500) AS t ON t.u = c.u
      ) AS _ket_d11
  ) AS _ket_d12
  LATERAL VIEW explode([struct('linear', if(n > 0, tv, 'Direct'), cast(if(n = 0, if(rk = 1, 1, 0), ok / n) AS DOUBLE))]) t_m AS m
  WHERE struct_element(m, 3) > 0) AS _ket_d13) AS _ket_d14) AS _ket_d15
WHERE un = 0
GROUP BY dim
ORDER BY convs DESC, dim
LIMIT 50001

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
-- no Doris equivalent: ket_canon
SELECT split_by_string(tv, '\t')[1] AS dim, count(DISTINCT u) AS visitors
FROM (SELECT * FROM (SELECT s.u AS u, s.st AS st, s.chan AS chan,
         concat(s.chan, '\t', s.d_cmp, '\t', s.d_src, '\t', s.d_med, '\t', s.d_cnt, '\t', s.d_trm, '\t', s.d_click, '\t', coalesce(x.uid, '')) AS tv
      FROM (
        SELECT session_id AS sid, ket_canon(any_value(user_id)) AS u, min(start_ts) AS st, max(is_bot) AS bot,
               min_by_merge(referring_domain) AS d_ref, min_by_merge(utm_source) AS d_src, min_by_merge(utm_medium) AS d_med,
               min_by_merge(utm_campaign) AS d_cmp, min_by_merge(utm_content) AS d_cnt, min_by_merge(utm_term) AS d_trm,
               min_by_merge(click_id) AS d_click, CASE WHEN (d_ref = '' AND d_src = '' AND d_med = '' AND d_click = '') THEN 'Direct' WHEN ((array_contains(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) AND regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')) THEN 'Paid Shopping' WHEN (array_contains(['gclid', 'gbraid', 'wbraid', 'msclkid'], d_click) OR ((array_contains(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) AND regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$'))) THEN 'Paid Search' WHEN (array_contains(['ttclid', 'li_fat_id', 'twclid'], d_click) OR ((array_contains(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) AND regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$'))) THEN 'Paid Social' WHEN ((array_contains(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) AND regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')) THEN 'Paid Video' WHEN (array_contains(['display', 'banner', 'expandable', 'interstitial', 'cpm'], lower(d_med))) THEN 'Display' WHEN (regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')) THEN 'Paid Other' WHEN ((array_contains(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]))) THEN 'Organic Shopping' WHEN ((array_contains(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) OR array_contains(['social', 'social-network', 'social-media', 'sm', 'social_network', 'social_media'], lower(d_med)) OR d_click = 'fbclid') THEN 'Organic Social' WHEN ((array_contains(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) OR regexp(lower(d_med), 'video')) THEN 'Organic Video' WHEN (array_contains(['chatgpt.com', 'chat.openai.com', 'perplexity.ai', 'gemini.google.com', 'claude.ai', 'copilot.microsoft.com', 'deepseek.com', 'meta.ai', 'grok.com', 'you.com', 'phind.com'], regexp_replace_one(lower(d_ref), '^www[.]', '')) OR array_contains(['chatgpt.com', 'chat.openai.com', 'perplexity.ai', 'gemini.google.com', 'claude.ai', 'copilot.microsoft.com', 'deepseek.com', 'meta.ai', 'grok.com', 'you.com', 'phind.com'], regexp_replace_one(lower(d_src), '^www[.]', '')) OR array_contains(['chatgpt', 'openai', 'perplexity', 'claude', 'gemini', 'copilot', 'deepseek', 'grok', 'phind'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) THEN 'AI Assistant' WHEN ((array_contains(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) OR lower(d_med) = 'organic') THEN 'Organic Search' WHEN ((array_contains(['email', 'e-mail', 'mail', 'newsletter', 'gmail', 'outlook'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['email', 'e-mail', 'mail', 'newsletter', 'gmail', 'outlook'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) OR array_contains(['email', 'e-mail', 'e_mail', 'newsletter'], lower(d_med))) THEN 'Email' WHEN (lower(d_med) = 'affiliate') THEN 'Affiliate' WHEN (lower(d_src) = 'sms' OR lower(d_med) = 'sms') THEN 'SMS' WHEN (ends_with(lower(d_med), 'push') OR regexp(lower(d_med), 'mobile|notification')) THEN 'Push' WHEN (d_ref != '' OR array_contains(['referral', 'app', 'link'], lower(d_med))) THEN 'Referral' ELSE 'Unknown' END AS chan
          FROM ket.sessions
          WHERE env_id = {env:UUID} AND session_id IN (SELECT session_id FROM ket.events
      WHERE env_id = {env:UUID} AND ts >= (convert_tz(cast(to_date({p0:String}) AS DATETIME(3)), {tz:String}, 'UTC')) AND ts < days_add((least(convert_tz(days_add(convert_tz(convert_tz(cast(to_date({p1:String}) AS DATETIME(3)), {tz:String}, 'UTC'), 'UTC', {tz:String}), 1), {tz:String}, 'UTC'), (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)), 1) AND session_id != '00000000-0000-0000-0000-000000000000')
          GROUP BY session_id
          HAVING bot = 0
      ) AS s
      LEFT JOIN (SELECT session_id AS sid,
             min_by(if(properties['$utm_id'] IS NOT NULL, cast(properties['$utm_id'] AS STRING), NULL), if(properties['$utm_id'] IS NOT NULL, ts, NULL)) AS uid
          FROM ket.events
          WHERE env_id = {env:UUID} AND session_id IN (SELECT session_id FROM ket.events
      WHERE env_id = {env:UUID} AND ts >= (convert_tz(cast(to_date({p0:String}) AS DATETIME(3)), {tz:String}, 'UTC')) AND ts < days_add((least(convert_tz(days_add(convert_tz(convert_tz(cast(to_date({p1:String}) AS DATETIME(3)), {tz:String}, 'UTC'), 'UTC', {tz:String}), 1), {tz:String}, 'UTC'), (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)), 1) AND session_id != '00000000-0000-0000-0000-000000000000') AND properties['$utm_id'] IS NOT NULL
          GROUP BY session_id) AS x ON x.sid = s.sid) AS _ket_d1 WHERE chan != 'Direct') AS _ket_d2
WHERE st >= (convert_tz(cast(to_date({p0:String}) AS DATETIME(3)), {tz:String}, 'UTC')) AND st < (least(convert_tz(days_add(convert_tz(convert_tz(cast(to_date({p1:String}) AS DATETIME(3)), {tz:String}, 'UTC'), 'UTC', {tz:String}), 1), {tz:String}, 'UTC'), (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))
GROUP BY dim
ORDER BY visitors DESC, dim
LIMIT 50001

-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1777766400000
-- p0 = "2026-05-01"
-- p1 = "2026-05-02"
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
-- no Doris equivalent: ket_canon
SELECT sum(cx) AS conversions, sum(tx) AS touchpoints
FROM (
  SELECT greatest(count(*), 500) - 500 AS cx, 0 AS tx FROM (SELECT concat('0:', cast(min_by(uuid, ets) AS STRING)) AS cid, 0 AS g, u,
         min(ets) AS ts, min_by(ev, ets) AS val, '' AS own
  FROM (SELECT uuid, ket_canon(user_id) AS u, ts AS ets, cast(ifnull(ifnull(cast(cast(properties['revenue'] AS STRING) AS DOUBLE), NULL), 0) * 1.0 AS DOUBLE) AS ev FROM ket.events
        WHERE env_id = {env:UUID} AND ts >= (convert_tz(cast(to_date({p0:String}) AS DATETIME(3)), {tz:String}, 'UTC')) AND ts < (least(convert_tz(days_add(convert_tz(convert_tz(cast(to_date({p1:String}) AS DATETIME(3)), {tz:String}, 'UTC'), 'UTC', {tz:String}), 1), {tz:String}, 'UTC'), (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) AND event = {p2:String} AND is_bot = 0) AS _ket_d1
  GROUP BY u) AS _ket_d7 GROUP BY g, if(u = 'ffffffff-ffff-ffff-ffff-ffffffffffff', cid, cast(u AS STRING))
  UNION ALL
  SELECT 0 AS cx, greatest(count(*), 500) - 500 AS tx FROM (SELECT * FROM (SELECT s.u AS u, s.st AS st, s.chan AS chan,
         concat(s.chan, '\t', s.d_cmp, '\t', s.d_src, '\t', s.d_med, '\t', s.d_cnt, '\t', s.d_trm, '\t', s.d_click, '\t', coalesce(x.uid, '')) AS tv
      FROM (
        SELECT session_id AS sid, ket_canon(any_value(user_id)) AS u, min(start_ts) AS st, max(is_bot) AS bot,
               min_by_merge(referring_domain) AS d_ref, min_by_merge(utm_source) AS d_src, min_by_merge(utm_medium) AS d_med,
               min_by_merge(utm_campaign) AS d_cmp, min_by_merge(utm_content) AS d_cnt, min_by_merge(utm_term) AS d_trm,
               min_by_merge(click_id) AS d_click, CASE WHEN (d_ref = '' AND d_src = '' AND d_med = '' AND d_click = '') THEN 'Direct' WHEN ((array_contains(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) AND regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')) THEN 'Paid Shopping' WHEN (array_contains(['gclid', 'gbraid', 'wbraid', 'msclkid'], d_click) OR ((array_contains(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) AND regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$'))) THEN 'Paid Search' WHEN (array_contains(['ttclid', 'li_fat_id', 'twclid'], d_click) OR ((array_contains(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) AND regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$'))) THEN 'Paid Social' WHEN ((array_contains(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) AND regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')) THEN 'Paid Video' WHEN (array_contains(['display', 'banner', 'expandable', 'interstitial', 'cpm'], lower(d_med))) THEN 'Display' WHEN (regexp(lower(d_med), '^(.*cp.*|ppc|retargeting|paid.*)$')) THEN 'Paid Other' WHEN ((array_contains(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['amazon', 'ebay', 'etsy', 'walmart', 'aliexpress', 'shopify', 'rakuten', 'mercadolibre'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]))) THEN 'Organic Shopping' WHEN ((array_contains(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['facebook', 'fb', 'instagram', 'ig', 'twitter', 'x', 't', 'linkedin', 'lnkd', 'reddit', 'pinterest', 'tiktok', 'snapchat', 'tumblr', 'quora', 'vk', 'weibo', 'discord', 'threads', 'bsky', 'mastodon', 'telegram', 'whatsapp', 'kakao', 'xing'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) OR array_contains(['social', 'social-network', 'social-media', 'sm', 'social_network', 'social_media'], lower(d_med)) OR d_click = 'fbclid') THEN 'Organic Social' WHEN ((array_contains(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['youtube', 'youtu', 'vimeo', 'twitch', 'dailymotion', 'wistia'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) OR regexp(lower(d_med), 'video')) THEN 'Organic Video' WHEN (array_contains(['chatgpt.com', 'chat.openai.com', 'perplexity.ai', 'gemini.google.com', 'claude.ai', 'copilot.microsoft.com', 'deepseek.com', 'meta.ai', 'grok.com', 'you.com', 'phind.com'], regexp_replace_one(lower(d_ref), '^www[.]', '')) OR array_contains(['chatgpt.com', 'chat.openai.com', 'perplexity.ai', 'gemini.google.com', 'claude.ai', 'copilot.microsoft.com', 'deepseek.com', 'meta.ai', 'grok.com', 'you.com', 'phind.com'], regexp_replace_one(lower(d_src), '^www[.]', '')) OR array_contains(['chatgpt', 'openai', 'perplexity', 'claude', 'gemini', 'copilot', 'deepseek', 'grok', 'phind'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) THEN 'AI Assistant' WHEN ((array_contains(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['google', 'bing', 'yahoo', 'duckduckgo', 'baidu', 'yandex', 'ecosia', 'ask', 'aol', 'naver', 'seznam', 'qwant', 'startpage', 'brave', 'kagi', 'sogou', 'daum'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) OR lower(d_med) = 'organic') THEN 'Organic Search' WHEN ((array_contains(['email', 'e-mail', 'mail', 'newsletter', 'gmail', 'outlook'], split_by_string(regexp_replace_one(lower(d_src), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1]) OR array_contains(['email', 'e-mail', 'mail', 'newsletter', 'gmail', 'outlook'], split_by_string(regexp_replace_one(lower(d_ref), '^(www|m|l|lm|mobile|search|out)[.]', ''), '.')[1])) OR array_contains(['email', 'e-mail', 'e_mail', 'newsletter'], lower(d_med))) THEN 'Email' WHEN (lower(d_med) = 'affiliate') THEN 'Affiliate' WHEN (lower(d_src) = 'sms' OR lower(d_med) = 'sms') THEN 'SMS' WHEN (ends_with(lower(d_med), 'push') OR regexp(lower(d_med), 'mobile|notification')) THEN 'Push' WHEN (d_ref != '' OR array_contains(['referral', 'app', 'link'], lower(d_med))) THEN 'Referral' ELSE 'Unknown' END AS chan
          FROM ket.sessions
          WHERE env_id = {env:UUID} AND session_id IN (SELECT session_id FROM ket.events
      WHERE env_id = {env:UUID} AND ts >= days_add((convert_tz(cast(to_date({p0:String}) AS DATETIME(3)), {tz:String}, 'UTC')), -30) AND ts < (least(convert_tz(days_add(convert_tz(convert_tz(cast(to_date({p1:String}) AS DATETIME(3)), {tz:String}, 'UTC'), 'UTC', {tz:String}), 1), {tz:String}, 'UTC'), (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))
        AND session_id != '00000000-0000-0000-0000-000000000000' AND ket_canon(user_id) IN (SELECT u FROM (SELECT concat('0:', cast(min_by(uuid, ets) AS STRING)) AS cid, 0 AS g, u,
         min(ets) AS ts, min_by(ev, ets) AS val, '' AS own
  FROM (SELECT uuid, ket_canon(user_id) AS u, ts AS ets, cast(ifnull(ifnull(cast(cast(properties['revenue'] AS STRING) AS DOUBLE), NULL), 0) * 1.0 AS DOUBLE) AS ev FROM ket.events
        WHERE env_id = {env:UUID} AND ts >= (convert_tz(cast(to_date({p0:String}) AS DATETIME(3)), {tz:String}, 'UTC')) AND ts < (least(convert_tz(days_add(convert_tz(convert_tz(cast(to_date({p1:String}) AS DATETIME(3)), {tz:String}, 'UTC'), 'UTC', {tz:String}), 1), {tz:String}, 'UTC'), (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) AND event = {p2:String} AND is_bot = 0) AS _ket_d2
  GROUP BY u) AS _ket_d3))
          GROUP BY session_id
          HAVING bot = 0
      ) AS s
      LEFT JOIN (SELECT session_id AS sid,
             min_by(if(properties['$utm_id'] IS NOT NULL, cast(properties['$utm_id'] AS STRING), NULL), if(properties['$utm_id'] IS NOT NULL, ts, NULL)) AS uid
          FROM ket.events
          WHERE env_id = {env:UUID} AND session_id IN (SELECT session_id FROM ket.events
      WHERE env_id = {env:UUID} AND ts >= days_add((convert_tz(cast(to_date({p0:String}) AS DATETIME(3)), {tz:String}, 'UTC')), -30) AND ts < (least(convert_tz(days_add(convert_tz(convert_tz(cast(to_date({p1:String}) AS DATETIME(3)), {tz:String}, 'UTC'), 'UTC', {tz:String}), 1), {tz:String}, 'UTC'), (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))
        AND session_id != '00000000-0000-0000-0000-000000000000' AND ket_canon(user_id) IN (SELECT u FROM (SELECT concat('0:', cast(min_by(uuid, ets) AS STRING)) AS cid, 0 AS g, u,
         min(ets) AS ts, min_by(ev, ets) AS val, '' AS own
  FROM (SELECT uuid, ket_canon(user_id) AS u, ts AS ets, cast(ifnull(ifnull(cast(cast(properties['revenue'] AS STRING) AS DOUBLE), NULL), 0) * 1.0 AS DOUBLE) AS ev FROM ket.events
        WHERE env_id = {env:UUID} AND ts >= (convert_tz(cast(to_date({p0:String}) AS DATETIME(3)), {tz:String}, 'UTC')) AND ts < (least(convert_tz(days_add(convert_tz(convert_tz(cast(to_date({p1:String}) AS DATETIME(3)), {tz:String}, 'UTC'), 'UTC', {tz:String}), 1), {tz:String}, 'UTC'), (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) AND event = {p2:String} AND is_bot = 0) AS _ket_d4
  GROUP BY u) AS _ket_d5)) AND properties['$utm_id'] IS NOT NULL
          GROUP BY session_id) AS x ON x.sid = s.sid) AS _ket_d6 WHERE chan != 'Direct') AS _ket_d8 GROUP BY u
) AS _ket_d9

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
