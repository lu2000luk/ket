defmodule Ket.Ingest.Rows do
  @moduledoc """
  Normalized events (`t:Ket.Ingest.event/0`) to backend-neutral rows (02 §6.4, §7.2): `rows/3` gives value lists in
  `columns/1` order with the logical type of each column in `types/1`; `encode/3` and `encode_each/3` hand them to
  the analytics backend's encoder (`Ket.Analytics.encode/2`, ClickHouse RowBinary), whose bytes the batcher sizes,
  hashes and inserts without looking inside.

  Routing by event name: `$heatmap` explodes into `heatmap_points` (02 §3.1), `$flag_exposure` goes to
  `flag_exposures` (05 §F5), `$flag_eval_summary` explodes its `$evals` into `flag_eval_counts` (05 §2.4, one row per
  flag, variant and source, at the event's minute), everything else to `events`. A `$consent` (the proof record the
  edge kept, 06 §5.3.2) is stored in `events` and also in `consent_records` (5-year retention, 06 §5.5.1). A `$groupidentify` that `Ket.Groups.enrich/2` resolved
  (columns `group_type_index`, `group_key`) also writes its `set`, `set_once` and `unset` keys to `group_properties` (02 §7.3).
  Column lists are in migration order with the type each value is encoded as; `properties` is sent as JSON text (`input_format_binary_read_json_as_string`,
  spike S-I3). Absent values are the zero UUID / empty string / 0 sentinels (OD-65), never NULL.

  A WAL event is the 14-tuple of `Ket.Ingest` (its last element, `identity_verified`, fills that column), or
  `{tuple, columns}` once enrichment (02 §6.5) has computed per-event columns (`received_at`, `ip`,
  `retention_days`, promoted context, `group_0..4`, `client_id`, ...): `columns` maps column atoms to values and
  overrides the defaults below. Without it `received_at` is `ts` and `retention_days` 365. `columns.event_source`
  fills `events.source` (default `sdk`; imports write `import:<kind>`, 12 §9.3): a separate key, since
  `consent_records` has a `source` column of its own.

  A `{:crash_raw, record}` entry (`Ket.Crashes.Ingest`, 06 §2.3) goes to `crash_occurrences`: its columns were
  computed at the edge; `payload` is stored as JSON text (zstd in the WAL).

  A `{:revenue, columns}` entry (`Ket.Revenue.Record`, 02 §7.8) goes to `revenue_events`: every column but `env_id`
  was computed by the revenue import job.

  A `{:crash_session, columns}` entry (`Ket.Crashes.Sessions`, 06 §2.7.4) goes to `release_sessions`: every column
  but `env_id` was computed at the edge.

  `{:otel_span, columns}`, `{:otel_log, columns}` and `{:otel_metric, columns}` entries (`Ket.Otel`, 12 §6.2) go to
  `otel_spans`, `otel_logs` and `otel_metrics`: every column but `env_id` was computed at the edge, timestamps as
  unix milliseconds (`ts`, `end_ts`, `observed_ts`, `start_ts`). Their column lists are the migration's
  (`Ket.Analytics.Schema`); `source` defaults to `otlp` and `integration_id` to zero (0397, pulls set both).

  A `{:request_trace, columns}` entry (`Ket.Traces.Store`, 13 §17.2) goes to `request_traces` the same way (its
  spans are `{:otel_span, columns}` entries of the same WAL record).

  An `{:otel_forward, entry}` entry (`Ket.Otel.Forward`, 21 §5.2) is stored nowhere: received telemetry of an
  environment with `otel.store: forward_only`, or a pulled item, in the log for the forwarders only.

  The `krm` WAL record kind (26 §12.4, `Ket.Krm.Ingest`): `{:krm_sample, columns}` and `{:krm_series, columns}`
  entries go to `krm_samples` and `krm_series` the same way (`ts`, `first_seen`, `last_seen` in unix ms).

  The `edge_http_log` WAL record kind (27 §10.1, `Ket.Railway.Edge`): `{:edge_http_log, columns}` entries go to
  `edge_http_logs` the same way (`ts` in unix ms).
  """

  alias Ket.Analytics.Schema

  @type table ::
          :events
          | :heatmap_points
          | :flag_exposures
          | :flag_eval_counts
          | :group_properties
          | :consent_records
          | :crash_occurrences
          | :revenue_events
          | :release_sessions
          | :otel_spans
          | :otel_logs
          | :otel_metrics
          | :request_traces
          | :krm_samples
          | :krm_series
          | :edge_http_logs

  @tables [
    :events,
    :heatmap_points,
    :flag_exposures,
    :flag_eval_counts,
    :group_properties,
    :consent_records,
    :crash_occurrences,
    :revenue_events,
    :release_sessions,
    :otel_spans,
    :otel_logs,
    :otel_metrics,
    :request_traces,
    :krm_samples,
    :krm_series,
    :edge_http_logs
  ]
  @otel %{
    otel_span: :otel_spans,
    otel_log: :otel_logs,
    otel_metric: :otel_metrics,
    request_trace: :request_traces,
    krm_sample: :krm_samples,
    krm_series: :krm_series,
    edge_http_log: :edge_http_logs
  }
  @otel_times ~w(ts end_ts observed_ts start_ts first_seen last_seen)a
  @otel_defaults %{source: "otlp", integration_id: <<0::128>>}
  @edge_defaults %{cache_status: "", security_action: "", worker_script: ""}
  @trace_defaults %{
    source: "",
    client_traced: 0,
    client_sampled: 0,
    edge_kind: "",
    edge_request_id: "",
    edge_region: "",
    edge_queue_us: 0,
    replica_id: "",
    replica_region: "",
    deployment_id: ""
  }
  @retention_days 365
  # 06 §5.5.1 `consent_records`: the 5-year proof period
  @consent_retention_days 1825
  # DateTime64(3) range ClickHouse reads back (1900..2299); out-of-range client clocks are clamped, not fatal
  @max_ms 10_413_791_999_999
  # `Date` is UInt16 days since 1970
  @max_day ~D[2149-06-06]
  @max_evals 10_000
  @viewports [320, 375, 414, 768, 1024, 1280, 1440, 1920]

  @lc "LowCardinality(String)"
  @dt "DateTime64(3, 'UTC')"

  @columns %{
    events:
      [env_id: "UUID", ts: @dt, event: @lc, uuid: "UUID", distinct_id: "String", user_id: "UUID"] ++
        [anonymous_id: "String", app_user_id: "String", session_id: "UUID", device_id: "UUID"] ++
        [client_id: "UUID"] ++
        Enum.map(
          ~w(os os_version browser browser_version device_type device_model device_manufacturer
             app_version app_build app_namespace lib lib_version locale timezone country_code region city)a,
          &{&1, @lc}
        ) ++
        [url: "String", host: @lc, pathname: "String", referrer: "String", referring_domain: @lc] ++
        Enum.map(
          ~w(utm_source utm_medium utm_campaign utm_content utm_term screen_name)a,
          &{&1, @lc}
        ) ++
        Enum.map(0..4, &{:"group_#{&1}", "String"}) ++
        [properties: "String", user_set: "String", identity_verified: "UInt8"] ++
        [consent: "UInt16", is_bot: "UInt8", ip: "IPv6", ts_offset_ms: "Int32"] ++
        [received_at: @dt, retention_days: "UInt16", source: @lc],
    heatmap_points: [
      env_id: "UUID",
      ts: @dt,
      uuid: "UUID",
      user_id: "UUID",
      session_id: "UUID",
      host: @lc,
      pathname: "String",
      viewport_bucket: "UInt16",
      type: "Enum8('click' = 1, 'rageclick' = 2)",
      x: "UInt16",
      y: "UInt32",
      retention_days: "UInt16"
    ],
    flag_exposures: [
      env_id: "UUID",
      flag_key: @lc,
      day: "Date",
      user_id: "UUID",
      variant: @lc,
      flag_id: "UUID",
      experiment_id: "SimpleAggregateFunction(max, UUID)",
      first_ts: "SimpleAggregateFunction(min, #{@dt})",
      last_ts: "SimpleAggregateFunction(max, #{@dt})",
      exposures: "SimpleAggregateFunction(sum, UInt64)",
      distinct_id: "SimpleAggregateFunction(any, String)",
      rule_id: "SimpleAggregateFunction(any, String)",
      flag_version: "SimpleAggregateFunction(max, UInt32)",
      client_id: "SimpleAggregateFunction(any, UUID)",
      retention_days: "SimpleAggregateFunction(max, UInt16)",
      reason: "SimpleAggregateFunction(any, #{@lc})",
      reason_detail: "SimpleAggregateFunction(any, #{@lc})",
      policy_model: "SimpleAggregateFunction(max, UInt32)"
    ],
    # 0160
    flag_eval_counts: [
      env_id: "UUID",
      ts: @dt,
      flag_key: @lc,
      variant: @lc,
      source: @lc,
      evals: "UInt64"
    ],
    group_properties: [
      env_id: "UUID",
      group_type_index: "UInt8",
      group_key: "String",
      key: "String",
      value: "String",
      value_type:
        "Enum8('null' = 0, 'bool' = 1, 'int' = 2, 'float' = 3, 'string' = 4, 'array' = 5, 'object' = 6, 'datetime' = 7)",
      version: "UInt64",
      is_deleted: "UInt8",
      ts: @dt
    ],
    # 0092
    consent_records:
      [env_id: "UUID", ts: @dt, uuid: "UUID", user_id: "UUID", distinct_id: "String"] ++
        [anonymous_id: "String", app_user_id: "String", session_id: "UUID", consent: "UInt16"] ++
        [purposes: "String", policy_version: "String", banner_version: "String", source: @lc] ++
        [gpc: "UInt8", tcf: "String", region: @lc, mode: @lc, received_at: @dt] ++
        [retention_days: "UInt16"],
    # 0005 plus 0066 (payload, identity_verified)
    crash_occurrences:
      [env_id: "UUID", ts: @dt, uuid: "UUID", issue_id: "UUID", fingerprint: "FixedString(16)"] ++
        [user_id: "UUID", distinct_id: "String", session_id: "UUID", device_id: "UUID"] ++
        [client_id: "UUID", release: @lc, platform: @lc, level: @lc, priority: "UInt8"] ++
        [handled: "UInt8", exception_type: @lc, message: "String", frames: "String", os: @lc] ++
        [os_version: @lc, device_model: @lc, app_version: @lc, country_code: @lc] ++
        [dump_key: "String", symbolicated: "UInt8", properties: "String", received_at: @dt] ++
        [retention_days: "UInt16", payload: "String", identity_verified: "UInt8"] ++
        [trace_id: "String"],
    # 0090
    revenue_events:
      [
        env_id: "UUID",
        source_id: "String",
        provider: @lc,
        event_key: "String",
        kind: @lc,
        ts: @dt
      ] ++
        [user_id: "UUID", distinct_id: "String", customer_id: "String", subscription_id: "String"] ++
        [transaction_id: "String", product: @lc, plan: @lc, interval: @lc] ++
        [interval_count: "UInt16", quantity: "UInt32", currency: @lc, amount_micros: "Int64"] ++
        [reporting_currency: @lc, reporting_amount_micros: "Int64", has_mrr: "UInt8"] ++
        [mrr_micros: "Int64", status: @lc, is_trial: "UInt8", period_start: @dt, period_end: @dt] ++
        [country: @lc, platform: @lc, properties: "String", received_at: @dt, version: "UInt64"],
    # 0087
    release_sessions:
      [
        env_id: "UUID",
        release: @lc,
        ts: @dt,
        session_id: "UUID",
        client_id: "UUID",
        user_id: "UUID"
      ] ++
        [
          status: "Enum8('ok' = 1, 'exited' = 2, 'errored' = 3, 'abnormal' = 4, 'crashed' = 5)",
          seq: "UInt32",
          errors: "UInt16",
          duration_ms: "UInt32",
          retention_days: "UInt16"
        ]
  }

  # 0235 / 0258 / 0552: the OTel tables', request_traces' and the KRM tables' columns as the migrations declare them
  # (written only by `Ket.Otel`, `Ket.Traces.Store` and `Ket.Krm.Ingest`)
  @columns Map.merge(
             @columns,
             Map.new(Map.values(@otel), fn t ->
               {t, Enum.zip(Enum.map(Schema.columns(t), &String.to_atom/1), Schema.types(t))}
             end)
           )

  @names Map.new(@columns, fn {t, cs} -> {t, Enum.map(cs, fn {c, _} -> Atom.to_string(c) end)} end)
  @types Map.new(@columns, fn {t, cs} -> {t, Enum.map(cs, &elem(&1, 1))} end)

  @doc "The tables events are routed to."
  @spec tables() :: [table()]
  def tables, do: @tables

  @doc "The column names of `table`, in insert order."
  @spec columns(table()) :: [String.t()]
  def columns(table), do: Map.fetch!(@names, table)

  @doc "The ClickHouse type each column of `table` is encoded as (`properties` is `String`: JSON text)."
  @spec types(table()) :: [String.t()]
  def types(table), do: Map.fetch!(@types, table)

  @doc "Insert settings for `table` (02 §6.4, S-I3); the batcher adds `insert_deduplication_token`."
  @spec settings(table()) :: keyword()
  def settings(table) when table in [:events, :crash_occurrences],
    do: [
      input_format_binary_read_json_as_string: 1,
      json_type_escape_dots_in_keys: 1,
      # one bad row must not fail a 100k-row batch; first write wins, as in the NIF
      type_json_skip_duplicated_paths: 1
    ]

  def settings(_), do: []

  @doc "The table an event is stored in."
  @spec table(Ket.Ingest.event() | {Ket.Ingest.event(), map()}) :: table() | nil
  def table({:otel_forward, _}), do: nil
  def table({:crash_raw, _}), do: :crash_occurrences
  def table({:revenue, _}), do: :revenue_events
  def table({:crash_session, _}), do: :release_sessions
  def table({kind, %{}}) when is_map_key(@otel, kind), do: Map.fetch!(@otel, kind)
  def table({ev, %{}}), do: table(ev)
  def table(ev) when elem(ev, 0) == "$heatmap", do: :heatmap_points
  def table(ev) when elem(ev, 0) == "$flag_exposure", do: :flag_exposures
  def table(ev) when elem(ev, 0) == "$flag_eval_summary", do: :flag_eval_counts
  def table(_), do: :events

  @doc "The encoded block of the rows `events` (of one env) produce for `table`, and the row count."
  @spec encode(table(), String.t(), [Ket.Ingest.event() | {Ket.Ingest.event(), map()}]) ::
          {non_neg_integer(), binary()}
  def encode(table, env_id, events) do
    rows = encode_each(table, env_id, events)
    {length(rows), IO.iodata_to_binary(rows)}
  end

  @doc "Like `encode/3`, one encoded binary per row (the batcher bisects a rejected batch by row)."
  @spec encode_each(table(), String.t(), [Ket.Ingest.event() | {Ket.Ingest.event(), map()}]) ::
          [binary()]
  def encode_each(table, env_id, events) do
    case Enum.filter(events, &routed?(&1, table)) do
      [] ->
        []

      mine ->
        env = env_bin(env_id)
        types = types(table)

        for ev <- mine,
            row <- rows(table, env_id, env, ev),
            do: [row] |> Ket.Analytics.encode(types) |> IO.iodata_to_binary()
    end
  end

  defp routed?({_, %{group_key: _}}, :group_properties), do: true
  defp routed?(_, :group_properties), do: false
  defp routed?({ev, %{}}, :consent_records), do: routed?(ev, :consent_records)
  defp routed?(ev, :consent_records), do: is_tuple(ev) and elem(ev, 0) == "$consent"
  defp routed?(ev, table), do: table(ev) == table

  @doc "Rows (value lists in `columns/1` order) for one event routed to `table`."
  @spec rows(table(), String.t(), Ket.Ingest.event() | {Ket.Ingest.event(), map()}) :: [list()]
  def rows(table, env_id, ev), do: rows(table, env_id, env_bin(env_id), ev)

  defp rows(:crash_occurrences, _env_id, env, {:crash_raw, rec}) do
    payload = rec.payload |> :zstd.decompress() |> IO.iodata_to_binary()
    # 0235's trace_id: absent from WAL records written before it
    row = %{trace_id: ""} |> Map.merge(rec.columns) |> Map.merge(%{env_id: env, payload: payload})
    [values(:crash_occurrences, row, %{})]
  end

  defp rows(:revenue_events, _env_id, env, {:revenue, columns}),
    do: [values(:revenue_events, Map.put(columns, :env_id, env), %{})]

  defp rows(:release_sessions, _env_id, env, {:crash_session, columns}),
    do: [values(:release_sessions, Map.put(columns, :env_id, env), %{})]

  defp rows(table, _env_id, env, {kind, %{} = columns}) when is_map_key(@otel, kind) do
    # 0262's source, 0407's client flags and 0566's edge columns: absent from request_trace WAL records written
    # before them; 0397's source and integration_id: absent from receiver entries (`otlp`, zero install), set by pulls
    # (`Ket.Otel.Import`); KRM's own tables and edge_http_logs (0567) take neither; 0582's Cloudflare columns: absent
    # from Railway's rows
    columns =
      cond do
        kind == :request_trace -> Map.merge(@trace_defaults, columns)
        kind == :edge_http_log -> Map.merge(@edge_defaults, columns)
        kind in [:krm_sample, :krm_series] -> columns
        true -> Map.merge(@otel_defaults, columns)
      end

    times = for k <- @otel_times, is_map_key(columns, k), into: %{}, do: {k, dt(columns[k])}
    [values(table, columns |> Map.merge(times) |> Map.put(:env_id, env), %{})]
  end

  defp rows(table, env_id, env, {ev, %{} = extra}), do: rows(table, env_id, env, ev, extra)
  defp rows(table, env_id, env, ev), do: rows(table, env_id, env, ev, %{})

  # group_0..4 come in `extra` from `Ket.Groups.enrich/2` (02 §6.5 step 7)
  defp rows(:events, env_id, env, ev, extra) do
    {name, ts, anon, app, session, _ctx, consent, uuid, props, set, set_once, unset, _groups,
     verified} = ev

    at = dt(ts)

    base = %{
      env_id: env,
      ts: at,
      event: name,
      uuid: uuid,
      distinct_id: app || anon,
      user_id: user_id(env_id, anon, app),
      anonymous_id: anon,
      app_user_id: app,
      session_id: session,
      properties: props || "{}",
      user_set: user_set(set, set_once, unset),
      identity_verified: if(verified, do: 1, else: 0),
      consent: consent,
      received_at: at,
      retention_days: @retention_days,
      # 0243: who collected it (`sdk`, or `import:<kind>` from `Ket.Ingest.ingest_internal/3`'s `source`)
      source: Map.get(extra, :event_source, "sdk")
    }

    [values(:events, base, extra)]
  end

  # the record fields `Ket.Compliance.Consent` kept; the env's event retention does not apply (5-year proof period)
  defp rows(:consent_records, env_id, env, ev, extra) do
    {_, ts, anon, app, session, _, consent, uuid, props, _, _, _, _, _} = ev
    p = json(props)
    at = dt(ts)

    base = %{
      env_id: env,
      ts: at,
      uuid: uuid,
      user_id: user_id(env_id, anon, app),
      distinct_id: app || anon,
      anonymous_id: anon,
      app_user_id: app,
      session_id: session,
      consent: consent,
      purposes: if(is_map(p["purposes"]), do: text_json(p["purposes"]), else: "{}"),
      policy_version: short(p["policy_version"]),
      banner_version: short(p["banner_version"]),
      source: short(p["source"]),
      gpc: if(p["gpc"] == true, do: 1, else: 0),
      tcf: if(is_binary(p["tcf"]), do: utf8_cut(p["tcf"], 8192), else: ""),
      region: short(p["region"]),
      mode: short(p["mode"]),
      received_at: at,
      retention_days: @consent_retention_days
    }

    [values(:consent_records, base, Map.take(extra, [:received_at]))]
  end

  defp rows(:heatmap_points, env_id, env, ev, extra) do
    {_, ts, anon, app, session, _, _, uuid, props, _, _, _, _, _} = ev
    p = json(props)
    {host, path} = location(p)

    base = %{
      env_id: env,
      ts: dt(ts),
      uuid: uuid,
      user_id: user_id(env_id, anon, app),
      session_id: session,
      host: host,
      pathname: path,
      viewport_bucket: viewport(p["$viewport_width"]),
      retention_days: @retention_days
    }

    for [x, y, type] <- List.wrap(p["$heatmap_points"]),
        is_integer(x) and x in 0..1000 and is_integer(y) and y in 0..0xFFFFFFFF and type in [1, 2] do
      values(:heatmap_points, Map.merge(base, %{x: x, y: y, type: type}), extra)
    end
  end

  defp rows(:flag_exposures, env_id, env, ev, extra) do
    {_, ts, anon, app, _, _, _, _, props, _, _, _, _, _} = ev
    p = json(props)
    at = dt(ts)

    case p["$flag"] do
      key when is_binary(key) and key != "" ->
        base = %{
          env_id: env,
          flag_key: key,
          day: Enum.min([DateTime.to_date(at), @max_day], Date),
          user_id: user_id(env_id, anon, app),
          variant: text(p["$variant"]),
          flag_id: uuid(p["$flag_id"]),
          experiment_id: uuid(p["$experiment_id"]),
          first_ts: at,
          last_ts: at,
          exposures: 1,
          distinct_id: app || anon,
          rule_id: text(p["$rule_id"]),
          flag_version: uint32(p["$flag_version"]),
          retention_days: @retention_days,
          reason: text(p["$reason"]),
          reason_detail: text(p["$reason_detail"]),
          policy_model: uint32(p["$policy_model"])
        }

        # the flag_exposures policy (06 §5.5.1); WAL entries from before it carry only the events days
        days = extra[:flag_retention_days] || extra[:retention_days] || @retention_days
        [values(:flag_exposures, base, Map.put(extra, :retention_days, days))]

      _ ->
        []
    end
  end

  # one row per `$evals` entry {flag_key, variant, source, evals > 0}; at most @max_evals per event, the rest dropped
  defp rows(:flag_eval_counts, _env_id, env, ev, _extra) do
    {_, ts, _, _, _, _, _, _, props, _, _, _, _, _} = ev
    at = dt(ts - rem(max(ts, 0), 60_000))

    for %{"flag_key" => k, "evals" => n} = e <-
          Enum.take(List.wrap(json(props)["$evals"]), @max_evals),
        is_binary(k) and byte_size(k) in 1..200 and is_integer(n) and n > 0 do
      values(
        :flag_eval_counts,
        %{
          env_id: env,
          ts: at,
          flag_key: k,
          variant: short(e["variant"]),
          source: short(e["source"]),
          evals: min(n, 0xFFFFFFFFFFFFFFFF)
        },
        %{}
      )
    end
  end

  # one row per `set`, `set_once` and `unset` key; keys over 200 bytes are skipped like user property keys.
  # `set` and `unset` rows have version = event time, so the latest wins; `set_once` rows a version below every
  # `set` row's and falling with time (`once_version/1`), so a set beats them and the earliest set_once wins.
  defp rows(:group_properties, _env_id, env, ev, extra) do
    {_, ts, _, _, _, _, _, _, _, set, set_once, unset, _, _} = ev
    at = max(ts, 0)

    base = %{
      env_id: env,
      group_type_index: extra.group_type_index,
      group_key: extra.group_key,
      ts: dt(ts)
    }

    ops =
      for({k, v} <- json(set_once), do: {k, v, once_version(at), 0}) ++
        for({k, v} <- json(set), do: {k, v, at, 0}) ++
        for(k <- List.wrap(unset), is_binary(k), do: {k, :null, at, 1})

    for {k, v, version, del} <- ops, byte_size(k) in 1..200 do
      row = %{
        key: k,
        value: text_json(v),
        value_type: vtype(v),
        version: version,
        is_deleted: del
      }

      values(:group_properties, Map.merge(base, row), %{})
    end
  end

  defp values(table, base, extra) do
    row = Map.merge(base, extra)
    for {c, _} <- Map.fetch!(@columns, table), do: Map.get(row, c)
  end

  @doc """
  Compares `columns/1` and `types/1` with the table on `conn` (02 §6.6 risk: column order coupling), through the
  backend (`Ket.Analytics.verify_columns/4`; ClickHouse describes `properties` as `JSON(...)`, it is sent as
  `String`).
  """
  @spec verify(DBConnection.conn() | atom | map, table()) ::
          :ok | {:error, {expected :: list(), actual :: list()}}
  def verify(conn, table),
    do: Ket.Analytics.verify_columns(table, columns(table), types(table), conn: conn)

  defp env_bin(env_id) do
    {:ok, bin} = Ket.ID.decode(env_id, "env")
    bin
  end

  # 02 §8.1: derived from the distinct id; the canonical id is resolved at query time
  defp user_id(env_id, anon, nil), do: derive(env_id, :anonymous, anon)
  defp user_id(env_id, _, app), do: derive(env_id, :app_user, app)

  defp derive(env_id, kind, id) do
    {:ok, {_, bin}} = env_id |> Ket.ID.derive_user(kind, id) |> Ket.ID.decode()
    bin
  end

  # shortcut: assumes `set` rows are stamped after 2020-09 (1.6e12 ms) and set_once rows before 2071 (3.2e12 ms);
  # outside that a set_once may tie or beat a set. An unset is a `set` row, so a later set_once stays hidden.
  @once_base 1_600_000_000_000
  defp once_version(ms), do: max(1, 2 * @once_base - max(ms, @once_base))

  defp dt(ms), do: ms |> max(0) |> min(@max_ms) |> DateTime.from_unix!(:millisecond)

  defp user_set(set, once, []) when not is_binary(set) and not is_binary(once), do: ""

  # `set` / `set_once` are JSON object text or absent; anything else in an old WAL record is ignored
  defp user_set(set, once, unset) do
    ops =
      for {k, v} <- [{"set", set}, {"set_once", once}], is_binary(v), do: [?", k, "\":", v]

    ops = if unset == [], do: ops, else: ops ++ [["\"unset\":", :json.encode(unset)]]
    IO.iodata_to_binary([?{, Enum.intersperse(ops, ?,), ?}])
  end

  defp json(nil), do: %{}

  defp json(text) do
    case :json.decode(text) do
      %{} = m -> m
      _ -> %{}
    end
  end

  defp location(p) do
    uri = if is_binary(p["$current_url"]), do: URI.parse(p["$current_url"]), else: %URI{}
    {str(p["$host"]) || uri.host || "", str(p["$pathname"]) || uri.path || ""}
  end

  defp viewport(w) when is_number(w),
    do: Enum.reduce(@viewports, 0, fn b, acc -> if w >= b, do: b, else: acc end)

  defp viewport(_), do: 0

  # a prefixed id (`flg_...`) or a plain UUID string
  defp uuid(v) when is_binary(v) do
    case {Ket.ID.decode(v), Ecto.UUID.dump(v)} do
      {{:ok, {_, bin}}, _} -> bin
      {_, {:ok, bin}} -> bin
      _ -> nil
    end
  end

  defp uuid(_), do: nil

  defp uint32(n) when is_integer(n) and n in 0..0xFFFFFFFF, do: n
  defp uint32(_), do: 0

  # at most `max` bytes, cut back to a UTF-8 boundary (a split sequence would break JSON encoding on read)
  defp utf8_cut(v, max) when byte_size(v) <= max, do: v

  defp utf8_cut(v, max) do
    Enum.find_value(0..3, "", fn n ->
      cut = binary_part(v, 0, max - n)
      if String.valid?(cut), do: cut
    end)
  end

  defp short(v) when is_binary(v) and byte_size(v) <= 200, do: v
  defp short(_), do: ""

  defp str(v) when is_binary(v) and v != "", do: v
  defp str(_), do: nil

  defp text_json(v), do: v |> :json.encode() |> IO.iodata_to_binary()

  defp vtype(:null), do: 0
  defp vtype(v) when is_boolean(v), do: 1
  defp vtype(v) when is_integer(v), do: 2
  defp vtype(v) when is_float(v), do: 3
  defp vtype(v) when is_binary(v), do: 4
  defp vtype(v) when is_list(v), do: 5
  defp vtype(_), do: 6

  defp text(nil), do: ""
  defp text(:null), do: ""
  defp text(v) when is_binary(v), do: v
  defp text(v), do: v |> :json.encode() |> IO.iodata_to_binary()
end
