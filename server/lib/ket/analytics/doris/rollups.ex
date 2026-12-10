defmodule Ket.Analytics.Doris.Rollups do
  @moduledoc """
  The ClickHouse materialized views as Doris statements (11 §4.1, §7.4): Doris has no insert triggers, so the
  writer runs one `INSERT INTO <target> SELECT … FROM stage_<source> WHERE _batch = '<label>' GROUP BY …` per
  rollup inside the batch's labeled transaction, next to the copy into the source table. Aggregate Key tables merge
  the inserted rows by key (`SUM`, `MIN`, `MAX`, `REPLACE_IF_NOT_NULL`, `HLL_UNION`, `AGG_STATE` `GENERIC`).

  One function per ClickHouse MV (the latest version of each: 0003 with 0178's non-empty values, 0004 with 0075's
  session columns, 0076, 0087, 0165's spend views, 0178's user_platforms_mv, 0235's otel_traces_mv), plus
  `user_overrides_map`, the Doris stand-in for the overrides dictionary (11 §4.1).
  `Ket.Analytics.Schema.rollups/0` lists the same targets; `doris_migrations_test.exs` checks both agree.
  """
  @zero "'00000000-0000-0000-0000-000000000000'"

  @doc "The rollup targets of `source`, in statement order."
  @spec targets(String.t()) :: [String.t()]
  def targets("events"),
    do:
      ~w(users user_event_counts user_devices user_platforms sessions event_hourly web_hourly group_activity)

  def targets("ai_requests"), do: ~w(ai_spend_daily ai_spend_15m)
  def targets("release_sessions"), do: ~w(release_health_daily)
  def targets("otel_spans"), do: ~w(otel_traces)
  def targets("user_id_overrides"), do: ~w(user_overrides_map)
  def targets(_), do: []

  @doc "The sources whose batches go through a staging table."
  @spec sources() :: [String.t()]
  def sources, do: ~w(events ai_requests release_sessions user_id_overrides otel_spans)

  @doc "The statements that copy a staged batch (`label`) of `source` into `source` and its rollups."
  @spec statements(String.t(), String.t(), [String.t()], String.t()) :: [String.t()]
  def statements(db, source, columns, label) do
    cols = Enum.map_join(columns, ", ", &"`#{&1}`")
    from = "#{db}.stage_#{source} AS e WHERE e._batch = '#{label}'"
    copy = "INSERT INTO #{db}.#{source} (#{cols}) SELECT #{cols} FROM #{from}"
    [copy | Enum.map(targets(source), &rollup(&1, db, from))]
  end

  defp rollup("users", db, from) do
    """
    INSERT INTO #{db}.users (`env_id`, `user_id`, `first_seen`, `last_seen`, `event_count`, `app_user_id`,
      `last_country`, `last_os`, `last_app_version`, `initial_referring_domain`, `initial_utm_source`, `retention_days`)
    SELECT e.env_id, e.user_id, min(e.ts), max(e.ts), count(*),
      #{latest("e.app_user_id")}, #{latest("e.country_code")}, #{latest("e.os")}, #{latest("e.app_version")},
      min_by_state(e.referring_domain, e.ts), min_by_state(e.utm_source, e.ts), max(e.retention_days)
    FROM #{from} AND e.is_bot = 0
    GROUP BY e.env_id, e.user_id
    """
  end

  defp rollup("user_event_counts", db, from) do
    """
    INSERT INTO #{db}.user_event_counts (`env_id`, `user_id`, `event`, `day`, `count`, `retention_days`)
    SELECT e.env_id, e.user_id, e.event, to_date(e.ts), count(*), max(e.retention_days)
    FROM #{from}
    GROUP BY e.env_id, e.user_id, e.event, to_date(e.ts)
    """
  end

  defp rollup("user_devices", db, from) do
    """
    INSERT INTO #{db}.user_devices (`env_id`, `user_id`, `device_id`, `first_seen`, `last_seen`, `event_count`,
      `client_id`, `os`, `os_version`, `browser`, `device_type`, `device_model`, `app_version`, `retention_days`)
    SELECT e.env_id, e.user_id, e.device_id, min(e.ts), max(e.ts), count(*), any_value(e.client_id),
      #{latest_of(~w(os os_version browser device_type device_model app_version))}, max(e.retention_days)
    FROM #{from} AND e.device_id != #{@zero}
    GROUP BY e.env_id, e.user_id, e.device_id
    """
  end

  defp rollup("user_platforms", db, from) do
    """
    INSERT INTO #{db}.user_platforms (`env_id`, `user_id`, `os`, `lib`, `first_seen`, `last_seen`, `event_count`,
      `os_version`, `device_type`, `device_model`, `browser`, `browser_version`, `lib_version`, `app_version`,
      `retention_days`)
    SELECT e.env_id, e.user_id, e.os, e.lib, min(e.ts), max(e.ts), count(*),
      #{latest_of(~w(os_version device_type device_model browser browser_version lib_version app_version))},
      max(e.retention_days)
    FROM #{from} AND e.is_bot = 0 AND (e.os != '' OR e.lib != '')
    GROUP BY e.env_id, e.user_id, e.os, e.lib
    """
  end

  defp rollup("sessions", db, from) do
    """
    INSERT INTO #{db}.sessions (`env_id`, `session_id`, `user_id`, `start_ts`, `end_ts`, `event_count`,
      `pageview_count`, `screen_count`, `autocapture_count`, `rageclick_count`, `entry_url`, `exit_url`,
      `entry_pathname`, `referring_domain`, `utm_source`, `utm_medium`, `utm_campaign`, `country_code`,
      `device_type`, `os`, `browser`, `app_version`, `client_id`, `is_bot`, `retention_days`, `utm_content`,
      `utm_term`, `region`, `city`, `locale`, `host`, `screen`, `click_id`, `entry_page`, `exit_page`)
    SELECT e.env_id, e.session_id, any_value(e.user_id), min(e.ts), max(e.ts), count(*),
      sum(if(e.event = '$pageview', 1, 0)), sum(if(e.event = '$screen', 1, 0)),
      sum(if(e.event = '$autocapture', 1, 0)), sum(if(e.event = '$rageclick', 1, 0)),
      min_by_state(e.url, e.ts), max_by_state(e.url, e.ts), min_by_state(e.pathname, e.ts),
      min_by_state(e.referring_domain, e.ts), min_by_state(e.utm_source, e.ts), min_by_state(e.utm_medium, e.ts),
      min_by_state(e.utm_campaign, e.ts), min_by_state(e.country_code, e.ts), min_by_state(e.device_type, e.ts),
      min_by_state(e.os, e.ts), min_by_state(e.browser, e.ts), max_by_state(e.app_version, e.ts),
      any_value(e.client_id), max(e.is_bot), max(e.retention_days),
      min_by_state(e.utm_content, e.ts), min_by_state(e.utm_term, e.ts), min_by_state(e.region, e.ts),
      min_by_state(e.city, e.ts), min_by_state(e.locale, e.ts), min_by_state(e.host, e.ts),
      min_by_state(
        if(#{prop("$screen_width")} IS NOT NULL,
           concat(cast(#{prop("$screen_width")} AS STRING), 'x', cast(#{prop("$screen_height")} AS STRING)), NULL),
        if(#{prop("$screen_width")} IS NOT NULL, e.ts, NULL)),
      min_by_state(#{click_id()}, if(#{click_id()} != '', e.ts, NULL)),
      min_by_state(if(e.event IN ('$pageview', '$screen'), #{page()}, NULL),
                   if(e.event IN ('$pageview', '$screen'), e.ts, NULL)),
      max_by_state(if(e.event IN ('$pageview', '$screen'), #{page()}, NULL),
                   if(e.event IN ('$pageview', '$screen'), e.ts, NULL))
    FROM #{from} AND e.session_id != #{@zero}
    GROUP BY e.env_id, e.session_id
    """
  end

  defp rollup("event_hourly", db, from) do
    """
    INSERT INTO #{db}.event_hourly (`env_id`, `event`, `hour`, `count`, `users`, `retention_days`)
    SELECT e.env_id, e.event, cast(date_trunc(e.ts, 'hour') AS DATETIME), count(*), hll_union(hll_hash(e.user_id)),
      max(e.retention_days)
    FROM #{from} AND e.is_bot = 0
    GROUP BY e.env_id, e.event, cast(date_trunc(e.ts, 'hour') AS DATETIME)
    """
  end

  defp rollup("web_hourly", db, from) do
    dims =
      "e.host, e.pathname, e.referring_domain, e.utm_source, e.utm_medium, e.utm_campaign, e.country_code, " <>
        "e.device_type, e.browser, e.os"

    """
    INSERT INTO #{db}.web_hourly (`env_id`, `hour`, `host`, `pathname`, `referring_domain`, `utm_source`,
      `utm_medium`, `utm_campaign`, `country_code`, `device_type`, `browser`, `os`, `pageviews`, `visitors`,
      `sessions`)
    SELECT e.env_id, cast(date_trunc(e.ts, 'hour') AS DATETIME), #{dims}, count(*),
      hll_union(hll_hash(e.user_id)),
      hll_union(if(e.session_id != #{@zero}, hll_hash(e.session_id), hll_empty()))
    FROM #{from} AND e.event = '$pageview' AND e.is_bot = 0
    GROUP BY e.env_id, cast(date_trunc(e.ts, 'hour') AS DATETIME), #{dims}
    """
  end

  # ClickHouse ARRAY JOINs the five group columns; a UNION ALL of the non-empty ones is plain SQL on every release
  defp rollup("group_activity", db, from) do
    groups =
      Enum.map_join(0..4, "\n  UNION ALL\n  ", fn i ->
        "SELECT e.env_id, #{i} AS gti, e.group_#{i} AS gkey, e.ts, e.user_id FROM #{from} " <>
          "AND e.is_bot = 0 AND e.group_#{i} != ''"
      end)

    """
    INSERT INTO #{db}.group_activity (`env_id`, `group_type_index`, `group_key`, `first_seen`, `last_seen`,
      `event_count`, `users`)
    SELECT g.env_id, g.gti, g.gkey, min(g.ts), max(g.ts), count(*), hll_union(hll_hash(g.user_id))
    FROM (
      #{groups}
    ) AS g
    GROUP BY g.env_id, g.gti, g.gkey
    """
  end

  defp rollup(spend, db, from) when spend in ["ai_spend_daily", "ai_spend_15m"] do
    {col, bucket} =
      if spend == "ai_spend_daily",
        do: {"day", "to_date(e.ts)"},
        else: {"bucket", "cast(minute_floor(e.ts, 15) AS DATETIME)"}

    keys =
      "e.key_id, e.user_id, e.alias_id, e.provider_connection_id, e.model_kind, e.resolved_model, e.app"

    """
    INSERT INTO #{db}.#{spend} (`env_id`, `#{col}`, `key_id`, `user_id`, `alias_id`, `provider_id`, `model_kind`,
      `upstream_model`, `app`, `requests`, `tokens`, `cost_micros`, `cache_read`)
    SELECT e.env_id, #{bucket}, #{keys}, count(*),
      sum(if(e.insured = 1, 0,
             cast(e.input_tokens AS LARGEINT) + e.output_tokens + e.cache_read_tokens + e.cache_write_tokens)),
      sum(greatest(e.cost_micros, 0)), sum(if(e.insured = 1, 0, e.cache_read_tokens))
    FROM #{from}
    GROUP BY e.env_id, #{bucket}, #{keys}
    """
  end

  # status is stored by name (11 §4.2): errored/abnormal/crashed are ClickHouse's toInt8(status) >= 3
  defp rollup("release_health_daily", db, from) do
    """
    INSERT INTO #{db}.release_health_daily (`env_id`, `release`, `client_id`, `day`, `sessions`, `errored`,
      `abnormal`, `crashed`, `users`, `crashed_users`, `retention_days`)
    SELECT e.env_id, e.release, e.client_id, to_date(e.ts),
      hll_union(hll_hash(e.session_id)),
      hll_union(if(e.status IN ('errored', 'abnormal', 'crashed'), hll_hash(e.session_id), hll_empty())),
      hll_union(if(e.status = 'abnormal', hll_hash(e.session_id), hll_empty())),
      hll_union(if(e.status = 'crashed', hll_hash(e.session_id), hll_empty())),
      hll_union(if(e.user_id != #{@zero}, hll_hash(e.user_id), hll_empty())),
      hll_union(if(e.status = 'crashed' AND e.user_id != #{@zero}, hll_hash(e.user_id), hll_empty())),
      max(e.retention_days)
    FROM #{from}
    GROUP BY e.env_id, e.release, e.client_id, to_date(e.ts)
    """
  end

  # 0235: one row per (trace, day, user); the root is the earliest span without a parent
  defp rollup("otel_traces", db, from) do
    """
    INSERT INTO #{db}.otel_traces (`env_id`, `day`, `trace_id`, `user_id`, `start_ts`, `end_ts`, `root_service`,
      `root_name`, `span_count`, `error_count`, `retention_days`, `source`)
    SELECT e.env_id, to_date(e.ts), e.trace_id, e.user_id, min(e.ts), max(e.end_ts),
      #{root("e.service_name")}, #{root("e.name")}, count(*), sum(if(e.status_code = 2, 1, 0)),
      max(e.retention_days), max(e.source)
    FROM #{from}
    GROUP BY e.env_id, to_date(e.ts), e.trace_id, e.user_id
    """
  end

  # the latest override of each user; a deleted one maps the user back to itself (0001's _latest view)
  defp rollup("user_overrides_map", db, from) do
    """
    INSERT INTO #{db}.user_overrides_map (`env_id`, `from_user_id`, `to_user_id`, `version`)
    SELECT e.env_id, e.from_user_id, if(e.is_deleted = 1, e.from_user_id, e.to_user_id), e.version
    FROM #{from}
    """
  end

  # ClickHouse's argMinStateIf(x, ts, parent_span_id = '')
  defp root(x),
    do:
      "min_by_state(if(e.parent_span_id = '', #{x}, NULL), if(e.parent_span_id = '', e.ts, NULL))"

  # 0178: the latest non-empty value (ClickHouse's argMaxStateIf(x, ts, x != ''))
  defp latest(x), do: "max_by_state(if(#{x} != '', #{x}, NULL), if(#{x} != '', e.ts, NULL))"
  defp latest_of(cols), do: Enum.map_join(cols, ", ", &latest("e.#{&1}"))

  defp prop(key), do: "e.properties['#{key}']"

  @click ~w($gclid $gbraid $wbraid $msclkid $ttclid $li_fat_id $twclid $fbclid)
  defp click_id do
    whens =
      Enum.map_join(
        @click,
        " ",
        &"WHEN #{prop(&1)} IS NOT NULL THEN '#{String.trim_leading(&1, "$")}'"
      )

    "(CASE #{whens} ELSE '' END)"
  end

  defp page, do: "if(e.event = '$screen', e.screen_name, e.pathname)"
end
