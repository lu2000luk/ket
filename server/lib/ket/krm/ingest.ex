defmodule Ket.Krm.Ingest do
  @moduledoc """
  `krm.ingest` (26 §8.2, §12.4, #552): a KRM agent's native batch into the KRM tables.

      body (≤ 8 MiB; Content-Encoding zstd through OTP `zstd`, gzip or none) → `application/x-krm-batch+protobuf`
      decoded in the `ket_wire` NIF (`Ket.Wire.krm_decode/1`) or `application/json` (the proto JSON mapping, for
      curl) → the token's monitor → ≤ 10 batches/s per monitor (429) → a seen `(batch_id, part)` answers
      `duplicate: true` → series caps (`max_series` per monitor, `max_series_per_env` per env; refused series are
      counted in `series_refused`) → WAL pressure (503 + Retry-After) → `Ket.Ingest.WAL.append/2` of the `krm` record
      kind (`{:krm_sample, columns}`, plus `{:krm_series, columns}` once per series and hour) → 200

  The `krm_samples` and `krm_series` batchers (`Ket.Ingest.Rows`) write the WAL records. Each sample carries its raw
  retention (`Ket.Krm.Retention`); labels drop `monitor`. A rise of the agent's `dropped_batches` writes a
  `krm.buffer.gap` point just before the batch's first point, so charts break there (`Ket.Krm.Read`). Points older
  than 10 minutes queue a re-roll of their range (`Ket.Krm.Rollup.dirty/4`). Logs in the batch (OTLP `ResourceLogs`,
  token scope `logs`) go to `otel_logs` with `source = 'krm'` through the OTLP receiver (`Ket.Krm.Otlp.logs/4`), and
  so do the OTLP requests apps sent to the agent's local receiver (26 §7.5, `Ket.Krm.Otlp.forward/4`).

  OTLP-mode agents reach `samples/3` through `Ket.Krm.Otlp`, so both transports land in the same rows.
  """

  alias Ket.Error
  alias Ket.Ingest.{Decompress, WAL}
  alias Ket.Krm.{ConfigVersion, IngestState, Monitor, Otlp, Retention, Rollup}

  @max_decoded 8 * 1024 * 1024
  @per_s 10
  @late_ms 600_000
  @future_ms 86_400_000
  @retry_wal 5
  @retry_pressure 30
  @max_u32 4_294_967_295
  @max_float_int trunc(1.0e308)
  # labels per series def (the NIF caps the same, `ket_wire` krm.rs)
  @max_labels 256
  # forwarded OTLP requests per batch (same)
  @max_otlp 100
  @gap "krm.buffer.gap"
  @kinds %{0 => "gauge", 1 => "gauge", 2 => "counter", 3 => "histogram"}
  @json_kinds %{
    "KIND_UNSPECIFIED" => 0,
    "KIND_GAUGE" => 1,
    "KIND_COUNTER" => 2,
    "KIND_HISTOGRAM" => 3,
    "gauge" => 1,
    "counter" => 2,
    "histogram" => 3
  }
  # `Signal` of krm.proto
  @signals %{
    0 => :metrics,
    1 => :logs,
    2 => :traces,
    "metrics" => :metrics,
    "logs" => :logs,
    "traces" => :traces,
    "SIGNAL_METRICS" => :metrics,
    "SIGNAL_LOGS" => :logs,
    "SIGNAL_TRACES" => :traces
  }
  @proto_types ~w(application/x-krm-batch+protobuf application/x-protobuf application/protobuf)

  @typedoc "A series as the core takes it: labels without `monitor`; `hash` covers them plus `monitor`."
  @type series_def :: %{
          name: String.t(),
          kind: String.t(),
          unit: String.t(),
          labels: %{String.t() => String.t()},
          hash: non_neg_integer()
        }
  @typedoc "`{ts_ms, value, min, max, count, p95}` (nil when absent)."
  @type point ::
          {integer(), number() | nil, number() | nil, number() | nil, integer() | nil,
           number() | nil}

  @doc "The largest decoded batch (8 MiB)."
  def max_decoded, do: @max_decoded

  ## decoding

  @doc """
  Decodes a request body: `{:ok, batch}` (the map of `Ket.Wire.krm_decode/1` plus `logs_format`) or an error
  (`unsupported_codec` 415, `payload_too_large` 413, `invalid_frame` 400).
  """
  @spec decode(binary(), String.t() | nil, String.t() | nil) :: {:ok, map()} | {:error, Error.t()}
  def decode(body, content_type, encoding) do
    with {:ok, format} <- format(content_type),
         {:ok, data} <- decompress(encoding, body),
         do: decode_body(format, data)
  end

  defp format(type) when is_binary(type) do
    base = type |> String.split(";") |> hd() |> String.trim() |> String.downcase()

    cond do
      base in @proto_types -> {:ok, :proto}
      base == "application/json" -> {:ok, :json}
      true -> codec_error()
    end
  end

  defp format(_), do: codec_error()

  defp codec_error,
    do:
      {:error,
       Error.new(
         :unsupported_codec,
         "content-type must be application/x-krm-batch+protobuf or application/json"
       )}

  defp decompress(encoding, body) do
    case Decompress.run(encoding, body, @max_decoded) do
      {:ok, data} ->
        {:ok, data}

      {:error, :payload_too_large} ->
        too_large("the batch is over 8 MiB decoded")

      {:error, :unsupported_codec} ->
        {:error, Error.new(:unsupported_codec, "unsupported content-encoding")}

      {:error, _} ->
        invalid("the body does not decompress")
    end
  end

  defp decode_body(:proto, data) do
    case Ket.Wire.krm_decode(data) do
      {:ok, b} ->
        # an unknown signal of a newer agent is skipped
        otlp = for {s, body} <- b.otlp, signal = @signals[s], do: {signal, body}
        {:ok, Map.merge(b, %{logs_format: :proto, otlp: otlp})}

      {:error, :batch_too_large} ->
        too_large("a batch holds at most 50 000 points, 50 000 defs and 256 labels per def")

      {:error, _} ->
        invalid("the body is not a krm.v1 Batch")
    end
  end

  defp decode_body(:json, data) do
    case Jason.decode(data) do
      {:ok, %{} = m} -> json_batch(m)
      _ -> invalid("the body is not a JSON object")
    end
  end

  # the proto JSON mapping (lowerCamelCase; snake_case is accepted too)
  defp json_batch(m) do
    with {:ok, id} <- batch_id(f(m, "batchId", "batch_id")),
         {:ok, config_version} <- str(f(m, "configVersion", "config_version")),
         {:ok, defs} <- json_list(f(m, "defs"), &json_def/1),
         {:ok, points} <- json_list(f(m, "points"), &json_point/1),
         true <- length(points) <= 50_000 || :too_many,
         logs when is_list(logs) <- f(m, "logs") || [],
         {:ok, otlp} <- json_list(f(m, "otlp"), &json_otlp/1),
         true <- length(otlp) <= @max_otlp || :too_many_otlp do
      {:ok,
       %{
         batch_id: id,
         seq: int(f(m, "seq")) || 0,
         sent_at_ms: int(f(m, "sentAtMs", "sent_at_ms")) || 0,
         config_version: config_version,
         defs: defs,
         points: points,
         logs: logs,
         logs_format: :json,
         otlp: otlp,
         stats: json_stats(f(m, "stats")),
         part: int(f(m, "part")) || 0,
         parts: int(f(m, "parts")) || 0
       }}
    else
      :too_many -> too_large("a batch holds at most 50 000 points")
      :too_many_otlp -> too_large("a batch holds at most #{@max_otlp} OTLP requests")
      {:error, %Error{}} = e -> e
      _ -> invalid("logs must be a list of ResourceLogs")
    end
  end

  defp json_otlp(%{} = o) do
    with %{} = o <- Map.put_new(o, "signal", 0),
         signal when signal != nil <- @signals[o["signal"]],
         {:ok, body} <- Base.decode64(to_string(o["body"])) do
      {:ok, {signal, body}}
    else
      _ -> invalid("every otlp entry has a signal (metrics, logs or traces) and a base64 body")
    end
  end

  defp json_otlp(_), do: invalid("every otlp entry is an object")

  defp f(m, camel, snake \\ nil), do: Map.get(m, camel, snake && Map.get(m, snake))

  defp batch_id(nil), do: {:ok, :crypto.strong_rand_bytes(16)}

  defp batch_id(s) when is_binary(s) do
    hex = String.replace(s, "-", "")

    cond do
      byte_size(hex) == 32 and match?({:ok, _}, Base.decode16(hex, case: :mixed)) ->
        Base.decode16(hex, case: :mixed)

      match?({:ok, <<_::binary-16>>}, Base.decode64(s)) ->
        Base.decode64(s)

      true ->
        invalid("batchId is 16 bytes (base64, hex or a UUID)")
    end
  end

  defp batch_id(_), do: invalid("batchId is 16 bytes (base64, hex or a UUID)")

  defp json_list(nil, _fun), do: {:ok, []}

  defp json_list(list, fun) when is_list(list) do
    Enum.reduce_while(list, {:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, v} -> {:cont, {:ok, [v | acc]}}
        e -> {:halt, e}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      e -> e
    end
  end

  defp json_list(_, _fun), do: invalid("defs and points are lists")

  defp json_def(%{"name" => name} = d) when is_binary(name) and name != "" do
    with {:ok, unit} <- str(f(d, "unit")),
         {:ok, labels} <- json_labels(f(d, "labels")) do
      {:ok,
       {int(f(d, "ref")) || 0, name, json_kind(f(d, "kind")), unit, labels,
        int(f(d, "hash")) || 0}}
    end
  end

  defp json_def(%{}), do: invalid("every def has a name")

  defp json_def(_), do: invalid("every def is an object")

  defp json_labels(l) when is_list(l) and length(l) > @max_labels, do: too_many_labels()

  defp json_labels(l) when is_list(l),
    do: l |> Enum.filter(&is_map/1) |> json_kvs(& &1["key"], & &1["value"])

  defp json_labels(%{} = l) when map_size(l) > @max_labels, do: too_many_labels()
  defp json_labels(%{} = l), do: json_kvs(l, &elem(&1, 0), &elem(&1, 1))
  defp json_labels(_), do: {:ok, []}

  defp json_kvs(kvs, key, value) do
    json_list(Enum.to_list(kvs), fn kv ->
      with {:ok, k} <- str(key.(kv)), {:ok, v} <- str(value.(kv)), do: {:ok, {k, v}}
    end)
  end

  defp too_many_labels, do: too_large("a def holds at most #{@max_labels} labels")

  # labels, units and configVersion are JSON scalars
  defp str(nil), do: {:ok, ""}
  defp str(v) when is_binary(v), do: {:ok, v}
  defp str(v) when is_number(v) or is_boolean(v), do: {:ok, to_string(v)}
  defp str(_), do: invalid("labels, unit and configVersion are strings")

  defp json_kind(k) when is_integer(k), do: k
  defp json_kind(k), do: Map.get(@json_kinds, k, 0)

  defp json_point(%{} = p),
    do:
      {:ok,
       {int(f(p, "ref")) || 0, int(f(p, "tsMs", "ts_ms")), num(f(p, "value")), num(f(p, "min")),
        num(f(p, "max")), int(f(p, "count")), num(f(p, "p95"))}}

  defp json_point(_), do: invalid("every point is an object")

  @stats ~w(points_collected series_active series_dropped buffer_bytes buffer_batches dropped_batches dropped_points
            send_errors resent_batches)a

  defp json_stats(%{} = s) do
    Map.new(@stats, fn a ->
      k = Atom.to_string(a)
      {a, int(f(s, k |> Macro.camelize() |> lower_first(), k)) || 0}
    end)
  end

  defp json_stats(_), do: nil

  defp lower_first(<<c::utf8, rest::binary>>), do: String.downcase(<<c::utf8>>) <> rest

  # proto JSON writes 64-bit integers as strings
  defp int(n) when is_integer(n), do: n

  defp int(s) when is_binary(s) do
    case Integer.parse(s) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp int(_), do: nil

  defp num(n) when is_float(n), do: n

  # an integer past the float range (a JSON 1e400 written out) is not a finite value: the point is dropped
  defp num(n) when is_integer(n) and n > -@max_float_int and n < @max_float_int, do: n
  defp num(s) when is_binary(s), do: s |> int() |> num()
  defp num(_), do: nil

  defp invalid(msg), do: {:error, Error.new(:invalid_frame, msg)}
  defp too_large(msg), do: {:error, Error.new(:payload_too_large, msg)}

  ## ingest

  @doc """
  Stores a decoded batch for the agent `auth` (`Ket.Krm.authenticate/2`): `{:ok, %{accepted, duplicate,
  config_version, series_refused, logs}}`.
  """
  @spec ingest(map(), map()) :: {:ok, map()} | {:error, Error.t()}
  def ingest(auth, batch) do
    with {:ok, m} <- Ket.Krm.agent_monitor(auth),
         # `KetWeb.Krm` counts the rate before reading the body (`rated: true`)
         :ok <- if(batch[:rated], do: :ok, else: rate(m)) do
      if IngestState.seen?(m.id, batch.batch_id, batch.part) do
        _ = Ket.Krm.contact(m)
        {:ok, answer(m, 0, true, 0, 0)}
      else
        store(auth, m, batch)
      end
    end
  end

  @doc false
  # ≤ 10 batches/s per monitor (26 §8.2)
  def rate(%Monitor{} = m) do
    if IngestState.rate_ok?(m.id, @per_s),
      do: :ok,
      else: {:error, Error.new(:rate_limited, "over 10 batches per second", %{retry_after: 1})}
  end

  defp answer(m, accepted, dup, refused, logs),
    do: %{
      accepted: accepted,
      duplicate: dup,
      config_version: m.config_version_id,
      series_refused: refused,
      logs: logs
    }

  defp store(auth, m, batch) do
    now = System.os_time(:millisecond)
    defs = batch.defs |> Enum.map(&def_map/1) |> with_hashes(m.name) |> Map.new(&{&1.ref, &1})

    items =
      for {ref, ts, value, mn, mx, count, p95} <- batch.points,
          is_map_key(defs, ref),
          do: {defs[ref], {ts, value, mn, mx, count, p95}}

    items = gap(m, batch.stats, items) ++ items
    {entries, stats} = samples(m, items, now)

    # logs first: a logs failure leaves nothing written, so the agent's resend does not append the samples twice
    with {:ok, logs} <- logs(auth, m, batch),
         :ok <- otlp(auth, m, batch[:otlp] || []),
         :ok <- append(m.env_id, entries) do
      published(m, items)
      IngestState.accepted(m.id, batch.batch_id, batch.part, batch.seq)
      late(m, stats, now)
      _ = Ket.Krm.contact(m)
      {:ok, answer(m, stats.accepted, false, stats.refused, logs)}
    end
  end

  defp def_map({ref, name, kind, unit, labels, hash}) do
    labels = Map.new(labels)

    %{
      ref: ref,
      name: name,
      kind: Map.get(@kinds, kind, "gauge"),
      unit: unit,
      labels: Map.delete(labels, "monitor"),
      hash: hash,
      hash_labels: Map.put_new(labels, "monitor", nil)
    }
  end

  # a def without the agent's hash (a hand-written JSON batch) gets the same function's hash over its labels plus
  # `monitor`
  defp with_hashes(defs, monitor) do
    missing = for d <- defs, d.hash in [nil, 0], do: d

    hashes =
      missing |> Enum.map(&{&1.name, hash_labels(&1, monitor)}) |> Ket.Wire.krm_series_hashes()

    by_ref = missing |> Enum.zip(hashes) |> Map.new(fn {d, h} -> {d.ref, h} end)

    Enum.map(defs, fn d ->
      d |> Map.put(:hash, Map.get(by_ref, d.ref, d.hash)) |> Map.delete(:hash_labels)
    end)
  end

  defp hash_labels(d, monitor),
    do: d.hash_labels |> Map.put("monitor", d.hash_labels["monitor"] || monitor) |> Enum.to_list()

  @doc """
  Sample entries (`{:krm_sample, columns}`, plus `{:krm_series, columns}` when a series' catalog row is due) for
  `items` of monitor `m` received at `now` (ms): `{entries, %{accepted, refused, dropped, min_ts, max_ts}}`. Points
  without a finite value or with a time before 1970 or over a day ahead are dropped; series past the caps are
  refused.
  """
  @spec samples(Monitor.t(), [{series_def(), point()}], integer()) :: {list(), map()}
  def samples(%Monitor{} = m, items, now) do
    cfg = config(m)
    max_env = env_cap(m.env_id)
    {:ok, mid} = Ket.ID.decode(m.id, "krm")
    hour = div(now, 3_600_000)
    acc = %{accepted: 0, refused: MapSet.new(), dropped: 0, min_ts: nil, max_ts: nil}

    ctx = %{m: m, mid: mid, cfg: cfg, max_env: max_env, hour: hour, now: now}
    {entries, acc} = Enum.reduce(items, {[], acc}, &item(&1, &2, ctx))
    {Enum.reverse(entries), %{acc | refused: MapSet.size(acc.refused)}}
  end

  defp item({d, p}, {out, acc}, ctx) do
    with p when p != nil <- valid(p, ctx.now),
         {:ok, due, first} <-
           IngestState.admit(
             ctx.m.env_id,
             ctx.m.id,
             d.hash,
             ctx.cfg.max_series,
             ctx.max_env,
             ctx.hour,
             ctx.now
           ) do
      out = [
        sample(ctx.mid, d, p, ctx.cfg) | catalog(due, ctx.mid, d, ctx.cfg, first, ctx.now) ++ out
      ]

      {out, seen(acc, elem(p, 0))}
    else
      nil -> {out, %{acc | dropped: acc.dropped + 1}}
      :refused -> {out, %{acc | refused: MapSet.put(acc.refused, d.hash)}}
    end
  end

  defp valid({ts, value, mn, mx, count, p95}, now)
       when is_integer(ts) and ts >= 0 and is_number(value) do
    if ts <= now + @future_ms, do: {ts, value, mn, mx, count, p95}
  end

  defp valid(_p, _now), do: nil

  defp seen(acc, ts),
    do: %{
      acc
      | accepted: acc.accepted + 1,
        min_ts: if(acc.min_ts, do: min(acc.min_ts, ts), else: ts),
        max_ts: if(acc.max_ts, do: max(acc.max_ts, ts), else: ts)
    }

  defp sample(mid, d, {ts, value, mn, mx, count, p95}, cfg),
    do:
      {:krm_sample,
       %{
         monitor_id: mid,
         metric: d.name,
         series_hash: d.hash,
         ts: ts,
         labels: d.labels,
         kind: d.kind,
         value: value * 1.0,
         v_min: float(mn),
         v_max: float(mx),
         v_p95: float(p95),
         v_count: if(is_integer(count) and count > 0, do: min(count, @max_u32), else: 1),
         retention_h: Retention.hours(cfg.retention, d.name, "raw")
       }}

  defp float(nil), do: nil
  defp float(v), do: v * 1.0

  defp catalog(false, _mid, _d, _cfg, _first, _now), do: []

  defp catalog(true, mid, d, cfg, first, now),
    do: [
      {:krm_series,
       %{
         metric: d.name,
         series_hash: d.hash,
         monitor_id: mid,
         labels: d.labels,
         kind: d.kind,
         unit: d.unit,
         first_seen: first,
         last_seen: now,
         retention_h: Retention.longest(cfg.retention, d.name)
       }}
    ]

  # the drops since the agent's previous batch: one `krm.buffer.gap` point just before this batch's first point
  defp gap(_m, nil, _items), do: []

  defp gap(m, %{dropped_batches: total}, items) do
    prev = IngestState.dropped(m.id, total)

    first =
      items
      |> Enum.map(fn {_, p} -> elem(p, 0) end)
      |> Enum.filter(&is_integer/1)
      |> Enum.min(fn -> nil end)

    if is_integer(prev) and total > prev and first != nil do
      [hash] = Ket.Wire.krm_series_hashes([{@gap, [{"monitor", m.name}]}])
      d = %{name: @gap, kind: "gauge", unit: "{batch}", labels: %{}, hash: hash}
      [{d, {first - 1, total - prev, nil, nil, nil, nil}}]
    else
      []
    end
  end

  @doc "The gap metric name (`krm.buffer.gap`)."
  def gap_metric, do: @gap

  @doc false
  # the monitor's compiled config (retention, max_series), cached per config version
  def config(%Monitor{config_version_id: v}) do
    IngestState.cached({:cfg, v}, fn ->
      config = if v, do: Ket.Repo.get(ConfigVersion, v) |> then(&(&1 && &1.config))
      %{retention: Retention.compile(config), max_series: (config || %{})["max_series"] || 20_000}
    end)
  end

  defp env_cap(env_id) do
    IngestState.cached({:env, env_id}, IngestState.env_ttl_s(), fn ->
      case Ket.Tenancy.get_environment(env_id) do
        nil -> 2_000_000
        env -> Ket.Krm.settings(env)["max_series_per_env"] || 2_000_000
      end
    end)
  end

  @doc """
  Telemetry `[:ket, :krm, :points]` with `%{env_id, monitor, items}` (`[{series_def, point}]`) after a batch of
  monitor `m` was stored: Grafana Live push listens (26 §17.3, `Ket.Grafana.LivePush`). Only the references are
  passed, so it costs nothing without a handler.
  """
  @spec published(Monitor.t(), list()) :: :ok
  def published(%Monitor{} = m, items),
    do:
      :telemetry.execute([:ket, :krm, :points], %{}, %{
        env_id: m.env_id,
        monitor: m.name,
        items: items
      })

  @doc false
  # WAL pressure (503) and the append
  def append(_env_id, []), do: :ok

  def append(env_id, entries) do
    cond do
      WAL.pressure() == :high ->
        {:error,
         Error.new(:unavailable, "ingest is shedding load", %{retry_after: @retry_pressure})}

      WAL.append(env_id, entries) == :ok ->
        # live boards (26 §16.1)
        Ket.Live.publish(env_id, entries)

      true ->
        {:error, Error.new(:unavailable, "ingest is unavailable", %{retry_after: @retry_wal})}
    end
  end

  defp logs(_auth, _m, %{logs: []}), do: {:ok, 0}

  defp logs(auth, m, %{logs: logs, logs_format: format}) do
    if Ket.Krm.scope?(auth, "logs"),
      do: Otlp.logs(auth, m, logs, format),
      else: {:ok, 0}
  end

  # what apps on the machine sent to the agent (26 §7.5); a request without the scope for its signal is skipped
  defp otlp(auth, m, requests) do
    Enum.reduce_while(requests, :ok, fn {signal, body}, :ok ->
      if signal != :logs or Ket.Krm.scope?(auth, "logs"),
        do: Otlp.forward(auth, m, signal, body) |> forwarded(),
        else: {:cont, :ok}
    end)
  end

  defp forwarded(:ok), do: {:cont, :ok}

  # the agent checked it before buffering, so only a bug gets here; refusing would make it resend forever
  defp forwarded({:error, %Error{code: c}}) when c in [:invalid_frame, :payload_too_large],
    do: {:cont, :ok}

  defp forwarded(e), do: {:halt, e}

  @doc false
  # points older than 10 minutes: their range is re-rolled at every level (26 §12.2)
  def late(_m, %{min_ts: nil}, _now), do: :ok

  def late(m, %{min_ts: lo, max_ts: hi}, now) do
    if lo < now - @late_ms, do: Rollup.dirty(m.env_id, m.id, lo, hi), else: :ok
  end
end
