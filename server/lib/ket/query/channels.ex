defmodule Ket.Query.Channels do
  @moduledoc """
  Channel classification (`$channel_type`, 02 §3.6): the default channel grouping computed at query time from
  the referring domain, `utm_source`, `utm_medium` and the paid click id, so a new list version reclassifies all
  history without a backfill. The lists are version 2 (`version/0`; R-28 added AI Assistant and moved Perplexity
  there from the search list). The classification is not editable per project in v1.

  The rules follow the GA4 default channel group, in order (first match wins). `brand` is the first label of a
  source or domain after a `www.`/`m.`/`l.`/`lm.`/`mobile.`/`search.`/`out.` prefix (`l.facebook.com` and
  `facebook` are both `facebook`, `google.co.uk` is `google`); a "paid" medium matches
  `^(.*cp.*|ppc|retargeting|paid.*)$`.

    1. `Direct` - no referrer, no source, no medium, no click id
    2. `Paid Shopping` - shopping brand and paid medium
    3. `Paid Search` - a `gclid`/`gbraid`/`wbraid`/`msclkid`, or search brand and paid medium
    4. `Paid Social` - a `ttclid`/`li_fat_id`/`twclid`, or social brand and paid medium
    5. `Paid Video` - video brand and paid medium
    6. `Display` - medium `display`, `banner`, `expandable`, `interstitial` or `cpm`
    7. `Paid Other` - any other paid medium
    8. `Organic Shopping`, 9. `Organic Social` (also a social medium or an `fbclid`, which Facebook adds to every
       outbound link), 10. `Organic Video`, 11. `Organic Search` (also medium `organic`) - by brand
    13. `Email` - email brand (`mail.google.com` is `mail`) or an email medium; 14. `Affiliate`; 15. `SMS`;
       16. `Push` (medium ending in `push`, or containing `mobile` or `notification`)
    17. `Referral` - any other referrer, or medium `referral`, `app` or `link`
    18. `Unknown` - the rest (a source or medium without a referrer that matches nothing)

  The brand lists are constants of this module, written into SQL as literals (never user input).
  """

  @version 2
  @search ~w(google bing yahoo duckduckgo baidu yandex ecosia ask aol naver seznam qwant startpage brave kagi
             sogou daum)
  # list version 2 (R-28): AI assistants by full domain; brands only where the first label is unambiguous
  @ai_domains ~w(chatgpt.com chat.openai.com perplexity.ai gemini.google.com claude.ai copilot.microsoft.com
                 deepseek.com meta.ai grok.com you.com phind.com)
  @ai_brands ~w(chatgpt openai perplexity claude gemini copilot deepseek grok phind)
  @social ~w(facebook fb instagram ig twitter x t linkedin lnkd reddit pinterest tiktok snapchat tumblr quora vk
             weibo discord threads bsky mastodon telegram whatsapp kakao xing)
  @video ~w(youtube youtu vimeo twitch dailymotion wistia)
  @shopping ~w(amazon ebay etsy walmart aliexpress shopify rakuten mercadolibre)
  @email ~w(email e-mail mail newsletter gmail outlook)
  @email_mediums ~w(email e-mail e_mail newsletter)
  @social_mediums ~w(social social-network social-media sm social_network social_media)
  @display_mediums ~w(display banner expandable interstitial cpm)
  @paid_search_ids ~w(gclid gbraid wbraid msclkid)
  @paid_social_ids ~w(ttclid li_fat_id twclid)

  # every word reaches SQL as a literal
  for w <-
        @search ++
          @ai_brands ++
          @social ++
          @video ++
          @shopping ++
          @email ++
          @email_mediums ++
          @social_mediums ++ @display_mediums ++ @paid_search_ids ++ @paid_social_ids,
      do: true = Regex.match?(~r/\A[a-z0-9_-]+\z/, w)

  for w <- @ai_domains, do: true = Regex.match?(~r/\A[a-z0-9.-]+\z/, w)

  @doc "The AI Assistant domains (list version 2)."
  def ai_domains, do: @ai_domains

  @doc "The version of the lists."
  def version, do: @version

  @doc "Click ids (`$gclid`, ...) in the order the click id expression checks them."
  def click_ids, do: @paid_search_ids ++ @paid_social_ids ++ ["fbclid"]

  @doc "The channel names, in rule order."
  def names,
    do: [
      "Direct",
      "Paid Shopping",
      "Paid Search",
      "Paid Social",
      "Paid Video",
      "Display",
      "Paid Other",
      "Organic Shopping",
      "Organic Social",
      "Organic Video",
      "AI Assistant",
      "Organic Search",
      "Email",
      "Affiliate",
      "SMS",
      "Push",
      "Referral",
      "Unknown"
    ]

  @doc """
  The channel of one touch as SQL. Arguments are SQL expressions (strings) for the referring domain, the UTM
  source, the UTM medium and the click id name (`gclid`, ... or `''`).
  """
  @spec sql(String.t(), String.t(), String.t(), String.t()) :: String.t()
  def sql(ref, src, med, click) do
    sb = brand(src)
    db = brand(ref)
    m = "lower(#{med})"
    paid = "match(#{m}, '^(.*cp.*|ppc|retargeting|paid.*)$')"
    is = fn list -> "(has(#{arr(list)}, #{sb}) OR has(#{arr(list)}, #{db}))" end

    rules = [
      {"#{ref} = '' AND #{src} = '' AND #{med} = '' AND #{click} = ''", "Direct"},
      {"#{is.(@shopping)} AND #{paid}", "Paid Shopping"},
      {"has(#{arr(@paid_search_ids)}, #{click}) OR (#{is.(@search)} AND #{paid})", "Paid Search"},
      {"has(#{arr(@paid_social_ids)}, #{click}) OR (#{is.(@social)} AND #{paid})", "Paid Social"},
      {"#{is.(@video)} AND #{paid}", "Paid Video"},
      {"has(#{arr(@display_mediums)}, #{m})", "Display"},
      {paid, "Paid Other"},
      {is.(@shopping), "Organic Shopping"},
      {"#{is.(@social)} OR has(#{arr(@social_mediums)}, #{m}) OR #{click} = 'fbclid'",
       "Organic Social"},
      {"#{is.(@video)} OR match(#{m}, 'video')", "Organic Video"},
      {ai(ref, src, sb), "AI Assistant"},
      {"#{is.(@search)} OR #{m} = 'organic'", "Organic Search"},
      {"#{is.(@email)} OR has(#{arr(@email_mediums)}, #{m})", "Email"},
      {"#{m} = 'affiliate'", "Affiliate"},
      {"lower(#{src}) = 'sms' OR #{m} = 'sms'", "SMS"},
      {"endsWith(#{m}, 'push') OR match(#{m}, 'mobile|notification')", "Push"},
      {"#{ref} != '' OR has(['referral', 'app', 'link'], #{m})", "Referral"}
    ]

    "multiIf(" <> Enum.map_join(rules, ", ", fn {c, n} -> "(#{c}), '#{n}'" end) <> ", 'Unknown')"
  end

  @doc "The click id name of an `events` row (its `properties.$gclid`, ...), `''` without one."
  @spec event_click_sql(String.t()) :: String.t()
  def event_click_sql(props \\ "properties") do
    cases = Enum.map_join(click_ids(), ", ", &"#{props}.`$#{&1}` IS NOT NULL, '#{&1}'")
    "multiIf(#{cases}, '')"
  end

  @doc "The channel of an `events` row (the `$channel_type` event property)."
  @spec event_sql() :: String.t()
  def event_sql, do: sql("referring_domain", "utm_source", "utm_medium", event_click_sql())

  defp ai(ref, src, sb) do
    domains = arr(@ai_domains)
    host = &"has(#{domains}, replaceRegexpOne(lower(#{&1}), '^www[.]', ''))"
    "#{host.(ref)} OR #{host.(src)} OR has(#{arr(@ai_brands)}, #{sb})"
  end

  defp brand(x),
    do:
      "splitByChar('.', replaceRegexpOne(lower(#{x}), '^(www|m|l|lm|mobile|search|out)[.]', ''))[1]"

  defp arr(list), do: "[" <> Enum.map_join(list, ", ", &"'#{&1}'") <> "]"
end
