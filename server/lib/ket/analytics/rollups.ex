defmodule Ket.Analytics.Rollups do
  @moduledoc """
  The rollups (ClickHouse materialized views, `Ket.Analytics.Schema.rollups/0`) for backends without triggers
  (11 §4.1, §7.2: `rollups: :writer`). Each spec names its source and target table, the filter, the group key and
  one aggregate per target column; the writer runs it over the batch it inserts into the source, in the same
  transaction, and merges the result into the target by key (`Ket.Analytics.DuckDB.Writer`).

  Aggregates: `{:count}`, `{:count_if, c}`, `{:sum, x}`, `{:min, x}`, `{:max, x}`, `{:any, x}`, `{:arg_max, v, k}`,
  `{:arg_min, v, k}`, `{:arg_max_if, v, k, c}`, `{:arg_min_if, v, k, c}`, `{:uniq, x}`, `{:uniq_if, x, c}`. A
  `uniq` target column is exploded (11 §7.2): its value joins the group key. Expressions are DuckDB SQL over the
  batch alias `e`; the ClickHouse MVs stay the reference (`analytics_rollups_test.exs` compares the results).
  """

  alias Ket.Analytics.DuckDB.Layout

  @zero "'00000000-0000-0000-0000-000000000000'::UUID"

  @argmax_events [
    last_country: "e.country_code",
    last_os: "e.os",
    last_app_version: "e.app_version"
  ]

  @screen ~s{concat(json_extract_string(e.properties, '$."$screen_width"'), 'x', json_extract_string(e.properties, '$."$screen_height"'))}
  @click_ids ~w($gclid $gbraid $wbraid $msclkid $ttclid $li_fat_id $twclid $fbclid)
  @page "CASE WHEN e.event = '$screen' THEN e.screen_name ELSE e.pathname END"
  @paged "e.event IN ('$pageview', '$screen')"

  @doc "Every rollup spec."
  @spec specs() :: [map]
  def specs do
    [
      %{
        name: "users_mv",
        source: "events",
        target: "users",
        where: "e.is_bot = 0",
        group: [env_id: "e.env_id", user_id: "e.user_id"],
        aggs:
          [
            first_seen: {:min, "e.ts"},
            last_seen: {:max, "e.ts"},
            event_count: {:count},
            app_user_id: {:arg_max_if, "e.app_user_id", "e.ts", "e.app_user_id <> ''"}
          ] ++
            for({c, x} <- @argmax_events, do: {c, latest(x)}) ++
            [
              initial_referring_domain: {:arg_min, "e.referring_domain", "e.ts"},
              initial_utm_source: {:arg_min, "e.utm_source", "e.ts"},
              retention_days: {:max, "e.retention_days"}
            ]
      },
      %{
        name: "user_event_counts_mv",
        source: "events",
        target: "user_event_counts",
        where: nil,
        group: [
          env_id: "e.env_id",
          user_id: "e.user_id",
          event: "e.event",
          day: "CAST(e.ts AS DATE)"
        ],
        aggs: [count: {:count}, retention_days: {:max, "e.retention_days"}]
      },
      %{
        name: "user_devices_mv",
        source: "events",
        target: "user_devices",
        where: "e.device_id <> #{@zero}",
        group: [env_id: "e.env_id", user_id: "e.user_id", device_id: "e.device_id"],
        aggs:
          [
            first_seen: {:min, "e.ts"},
            last_seen: {:max, "e.ts"},
            event_count: {:count},
            client_id: {:any, "e.client_id"}
          ] ++
            for(
              c <- ~w(os os_version browser device_type device_model app_version)a,
              do: {c, latest("e.#{c}")}
            ) ++ [retention_days: {:max, "e.retention_days"}]
      },
      %{
        name: "user_platforms_mv",
        source: "events",
        target: "user_platforms",
        where: "e.is_bot = 0 AND (e.os <> '' OR e.lib <> '')",
        group: [env_id: "e.env_id", user_id: "e.user_id", os: "e.os", lib: "e.lib"],
        aggs:
          [first_seen: {:min, "e.ts"}, last_seen: {:max, "e.ts"}, event_count: {:count}] ++
            for(
              c <-
                ~w(os_version device_type device_model browser browser_version lib_version app_version)a,
              do: {c, latest("e.#{c}")}
            ) ++ [retention_days: {:max, "e.retention_days"}]
      },
      %{
        name: "sessions_mv",
        source: "events",
        target: "sessions",
        where: "e.session_id <> #{@zero}",
        group: [env_id: "e.env_id", session_id: "e.session_id"],
        aggs: sessions_aggs()
      },
      %{
        name: "event_hourly_mv",
        source: "events",
        target: "event_hourly",
        where: "e.is_bot = 0",
        group: [env_id: "e.env_id", event: "e.event", hour: "date_trunc('hour', e.ts)"],
        aggs: [
          count: {:count},
          users: {:uniq, "e.user_id"},
          retention_days: {:max, "e.retention_days"}
        ]
      },
      %{
        name: "web_hourly_mv",
        source: "events",
        target: "web_hourly",
        where: "e.event = '$pageview' AND e.is_bot = 0",
        group:
          [env_id: "e.env_id", hour: "date_trunc('hour', e.ts)"] ++
            for(
              c <-
                ~w(host pathname referring_domain utm_source utm_medium utm_campaign country_code device_type browser os)a,
              do: {c, "e.#{c}"}
            ),
        aggs: [
          pageviews: {:count},
          visitors: {:uniq, "e.user_id"},
          sessions: {:uniq_if, "e.session_id", "e.session_id <> #{@zero}"}
        ]
      },
      %{
        name: "group_activity_mv",
        source: "events",
        target: "group_activity",
        where: "e.is_bot = 0",
        from:
          "{batch} AS e, unnest(list_filter([" <>
            Enum.map_join(0..4, ", ", &"{'i': #{&1}::UTINYINT, 'k': e.group_#{&1}}") <>
            "], lambda x: x.k <> '')) AS ga(g)",
        group: [env_id: "e.env_id", group_type_index: "g.i", group_key: "g.k"],
        aggs: [
          first_seen: {:min, "e.ts"},
          last_seen: {:max, "e.ts"},
          event_count: {:count},
          users: {:uniq, "e.user_id"}
        ]
      },
      spend("ai_spend_daily_mv", "ai_spend_daily", :day, "CAST(e.ts AS DATE)"),
      spend("ai_spend_15m_mv", "ai_spend_15m", :bucket, "time_bucket(INTERVAL 15 MINUTE, e.ts)"),
      %{
        name: "release_health_daily_mv",
        source: "release_sessions",
        target: "release_health_daily",
        where: nil,
        group: [
          env_id: "e.env_id",
          release: "e.release",
          client_id: "e.client_id",
          day: "CAST(e.ts AS DATE)"
        ],
        aggs: [
          sessions: {:uniq, "e.session_id"},
          errored: {:uniq_if, "e.session_id", "e.status IN ('errored', 'abnormal', 'crashed')"},
          abnormal: {:uniq_if, "e.session_id", "e.status = 'abnormal'"},
          crashed: {:uniq_if, "e.session_id", "e.status = 'crashed'"},
          users: {:uniq_if, "e.user_id", "e.user_id <> #{@zero}"},
          crashed_users:
            {:uniq_if, "e.user_id", "e.status = 'crashed' AND e.user_id <> #{@zero}"},
          retention_days: {:max, "e.retention_days"}
        ]
      },
      %{
        name: "otel_traces_mv",
        source: "otel_spans",
        target: "otel_traces",
        where: nil,
        group: [
          env_id: "e.env_id",
          day: "CAST(e.ts AS DATE)",
          trace_id: "e.trace_id",
          user_id: "e.user_id"
        ],
        aggs: [
          start_ts: {:min, "e.ts"},
          end_ts: {:max, "e.end_ts"},
          root_service: {:arg_min_if, "e.service_name", "e.ts", "e.parent_span_id = ''"},
          root_name: {:arg_min_if, "e.name", "e.ts", "e.parent_span_id = ''"},
          span_count: {:count},
          error_count: {:count_if, "e.status_code = 2"},
          retention_days: {:max, "e.retention_days"},
          source: {:max, "e.source"}
        ]
      }
    ]
  end

  defp sessions_aggs do
    click =
      Enum.map_join(
        @click_ids,
        " ",
        &"WHEN #{present(&1)} THEN '#{&1 |> String.trim_leading("$")}'"
      )

    any_click = Enum.map_join(@click_ids, " OR ", &present/1)

    [
      user_id: {:any, "e.user_id"},
      start_ts: {:min, "e.ts"},
      end_ts: {:max, "e.ts"},
      event_count: {:count},
      pageview_count: {:count_if, "e.event = '$pageview'"},
      screen_count: {:count_if, "e.event = '$screen'"},
      autocapture_count: {:count_if, "e.event = '$autocapture'"},
      rageclick_count: {:count_if, "e.event = '$rageclick'"},
      entry_url: {:arg_min, "e.url", "e.ts"},
      exit_url: {:arg_max, "e.url", "e.ts"},
      entry_pathname: {:arg_min, "e.pathname", "e.ts"}
    ] ++
      for(
        c <-
          ~w(referring_domain utm_source utm_medium utm_campaign country_code device_type os browser)a,
        do: {c, {:arg_min, "e.#{c}", "e.ts"}}
      ) ++
      [
        app_version: {:arg_max, "e.app_version", "e.ts"},
        client_id: {:any, "e.client_id"},
        is_bot: {:max, "e.is_bot"},
        retention_days: {:max, "e.retention_days"}
      ] ++
      for(
        c <- ~w(utm_content utm_term region city locale host)a,
        do: {c, {:arg_min, "e.#{c}", "e.ts"}}
      ) ++
      [
        screen: {:arg_min_if, @screen, "e.ts", present("$screen_width")},
        click_id: {:arg_min_if, "CASE #{click} ELSE '' END", "e.ts", any_click},
        entry_page: {:arg_min_if, @page, "e.ts", @paged},
        exit_page: {:arg_max_if, @page, "e.ts", @paged}
      ]
  end

  # 0178: the latest non-empty value, so an event without it never blanks what earlier events carried
  defp latest(x), do: {:arg_max_if, x, "e.ts", "#{x} <> ''"}

  defp present(key), do: "json_extract_string(e.properties, '$.\"#{key}\"') IS NOT NULL"

  defp spend(name, target, bucket_col, bucket) do
    %{
      name: name,
      source: "ai_requests",
      target: target,
      where: nil,
      group: [
        {:env_id, "e.env_id"},
        {bucket_col, bucket},
        key_id: "e.key_id",
        user_id: "e.user_id",
        alias_id: "e.alias_id",
        provider_id: "e.provider_connection_id",
        model_kind: "e.model_kind",
        upstream_model: "e.resolved_model",
        app: "e.app"
      ],
      aggs: [
        requests: {:count},
        tokens:
          {:sum,
           "CASE WHEN e.insured = 1 THEN 0 ELSE CAST(e.input_tokens AS UBIGINT) + e.output_tokens + e.cache_read_tokens + e.cache_write_tokens END"},
        cost_micros: {:sum, "CAST(greatest(e.cost_micros, 0) AS UBIGINT)"},
        cache_read:
          {:sum, "CAST(CASE WHEN e.insured = 1 THEN 0 ELSE e.cache_read_tokens END AS UBIGINT)"}
      ]
    }
  end

  @doc "The specs whose source is `table`."
  @spec for_source(String.t()) :: [map]
  def for_source(table), do: Enum.filter(specs(), &(&1.source == table))

  @doc """
  The DuckDB `SELECT` of a spec over `batch` (a table of source rows): one row per target key, with the target's
  column names (an `argMax`/`argMin` state as the value and its key `c__k`).
  """
  @spec select(map, String.t()) :: String.t()
  def select(spec, batch) do
    {keys, cols} =
      Enum.reduce(spec.aggs, {spec.group, []}, fn {c, agg}, {keys, cols} ->
        case agg(c, agg) do
          {:key, expr} -> {keys ++ [{c, expr}], cols}
          {:cols, list} -> {keys, cols ++ list}
        end
      end)

    from = String.replace(Map.get(spec, :from, "{batch} AS e"), "{batch}", batch)
    where = if spec.where, do: " WHERE " <> spec.where, else: ""

    "SELECT " <>
      Enum.map_join(keys ++ cols, ", ", fn {c, x} -> ~s(#{x} AS "#{c}") end) <>
      " FROM " <> from <> where <> " GROUP BY ALL"
  end

  # an exploded uniq joins the group key; a value that fails the condition is the sentinel
  defp agg(_c, {:uniq, x}), do: {:key, x}

  defp agg(_c, {:uniq_if, x, cond}),
    do: {:key, "CASE WHEN #{cond} THEN #{x} ELSE '#{Layout.sentinel()}'::UUID END"}

  defp agg(c, agg), do: {:cols, agg_cols(agg, c)}

  defp agg_cols({:count}, c), do: [{c, "count(*)"}]
  defp agg_cols({:count_if, cond}, c), do: [{c, "count(*) FILTER (WHERE #{cond})"}]
  defp agg_cols({f, x}, c) when f in [:sum, :min, :max], do: [{c, "#{f}(#{x})"}]
  defp agg_cols({:any, x}, c), do: [{c, "any_value(#{x})"}]
  defp agg_cols({:arg_max, v, k}, c), do: [{c, "arg_max(#{v}, #{k})"}, {"#{c}__k", "max(#{k})"}]
  defp agg_cols({:arg_min, v, k}, c), do: [{c, "arg_min(#{v}, #{k})"}, {"#{c}__k", "min(#{k})"}]

  defp agg_cols({:arg_max_if, v, k, cond}, c),
    do: [
      {c, "coalesce(arg_max(#{v}, #{k}) FILTER (WHERE #{cond}), '')"},
      {"#{c}__k", "coalesce(max(#{k}) FILTER (WHERE #{cond}), '-infinity'::TIMESTAMP)"}
    ]

  defp agg_cols({:arg_min_if, v, k, cond}, c),
    do: [
      {c, "coalesce(arg_min(#{v}, #{k}) FILTER (WHERE #{cond}), '')"},
      {"#{c}__k", "coalesce(min(#{k}) FILTER (WHERE #{cond}), 'infinity'::TIMESTAMP)"}
    ]
end
