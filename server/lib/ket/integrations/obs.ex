defmodule Ket.Integrations.Obs do
  @moduledoc """
  Observability kinds (R-40, 21 §3.2, #397): an integration kind that also implements this behaviour reads and
  writes a vendor's traces, logs and metrics.

    * `matrix/0`: per capability (`push`, `pull`, `federated`, `backfill`, `export`) the signals it covers
      (`traces`, `logs`, `metrics`) and the vendor's limits (`page_size`, `max_range_s`, `retention_days`,
      `rate_limit`), plus `verify` notes (facts not re-checked against the vendor's docs, 21 §3.4).
      `integrations.kinds` returns it as `matrix`.
    * `push_guide/2`: the vendor side of the fan-out guide (`guide/4` adds Ket's side): the Collector exporter
      (`collector`: `%{"name", "config"}`), the Alloy component (`alloy`: `%{"component", "body"}`) and `notes`.
    * `pull/3` and `backfill/3`: read one page of `%{signal, from_ms, to_ms, limit}` (a half-open window):
      `{:ok, %{request, count, newest_ms, full}}` with `request` an OTLP/JSON export request
      (`Ket.Integrations.Obs.Otlp`), `full` when the vendor's page limit was hit; `{:rate_limited, ms | nil}` on a
      `429`; `{:partial, message}` when the vendor stopped before it had read the window (a scan limit, a timeout):
      the runner asks for smaller windows, and fails with the message when the smallest is still too much;
      `{:error, message}`. A page with `truncated: true` lacks series the vendor did not return.
    * `encode/3`: an OTLP/JSON export request of Ket's data as the vendor's wire request
      (`%{method, url, headers, body}`; `auth: false` when the install's bearer or basic credentials are for the
      read API only and must not be sent), for `telemetry_sink` installs (`Ket.Otel.Export`); `{:retry, ms | nil}`
      when something it has to look up first is unavailable for now.
    * The kind's `query/3` (`Ket.Integrations.Kind`) also answers a normalized query (`Ket.Obs.Query`) struct for
      the federation layer; a plain map stays the `data_source` passthrough.

  Runs (`sync/4`, called from the kind's `sync/3`): a live pull (`:sync`, scheduled every `interval_s` by
  `Ket.Integrations.Jobs.Pull`) reads each pulled signal from its cursor minus the overlap window up to now, oldest
  window first, halving a window whose page came back full (down to one second); a `backfill` run reads its range
  newest window first, halving the window on a full page and doubling it while pages stay small, resumable from
  the install's cursor. Each page is written by the sink (`Ket.Otel.Import`: the 12 §6.2 normalization, linking
  and PII policy, an anti-join on the stored keys, one insert with the page's dedupe token), and the cursor moves
  only after it. A pull stops at a `429` (the next run continues); a backfill waits `Retry-After` (≤ 60 s) up to
  5 times. Per run at most `max_items_per_min` × the interval in minutes are read (21 §4.2).

  Freshness (`freshness/2`): a pulling install whose newest pulled item is older than 3 × its interval is
  `degraded` (21 §4.2).
  """
  alias Ket.Ingest.EnvConfig
  alias Ket.Integrations
  alias Ket.Integrations.Obs.Otlp

  @signals ~w(traces logs metrics)
  @caps %{
    "pull" => "otel_pull",
    "backfill" => "otel_backfill",
    "federated" => "otel_federated",
    "export" => "telemetry_sink"
  }
  @min_window 1_000
  @max_depth 16
  @max_waits 5
  @max_wait_ms 60_000
  @default_page 500
  @default_max_range_s 86_400

  @type page :: %{
          required(:request) => map(),
          required(:count) => non_neg_integer(),
          required(:newest_ms) => non_neg_integer() | nil,
          required(:full) => boolean(),
          optional(:truncated) => boolean()
        }
  @type page_request :: %{
          required(:signal) => String.t(),
          required(:from_ms) => non_neg_integer(),
          required(:to_ms) => non_neg_integer(),
          required(:limit) => pos_integer()
        }
  @type page_result ::
          {:ok, page()}
          | {:rate_limited, non_neg_integer() | nil}
          | {:partial, String.t()}
          | {:error, String.t()}

  @callback matrix() :: map()
  @callback push_guide(Ket.Integrations.Kind.install() | nil, keyword()) :: map()
  @callback pull(Ket.Integrations.Kind.install(), page_request(), keyword()) :: page_result()
  @callback backfill(Ket.Integrations.Kind.install(), page_request(), keyword()) :: page_result()
  @callback encode(Ket.Integrations.Kind.install(), String.t(), map()) ::
              {:ok, map()} | {:retry, non_neg_integer() | nil} | {:error, String.t()}

  @doc "The node's cache of what kinds look up at a vendor (`Ket.Integrations.child_specs/0`)."
  def cache, do: :ket_obs_lookups

  @doc "The signals."
  def signals, do: @signals

  @doc "Whether kind module `mod` is an observability kind."
  @spec kind?(module()) :: boolean()
  def kind?(mod), do: Code.ensure_loaded?(mod) and function_exported?(mod, :matrix, 0)

  @doc "The signals of `mod` for matrix capability `cap` (`pull`, `backfill`, ...)."
  @spec signals(module(), String.t()) :: [String.t()]
  def signals(mod, cap), do: get_in(mod.matrix(), [cap, "signals"]) || []

  @doc "The vendor limit `key` of `cap` in `mod`'s matrix, or `default`."
  def limit(mod, cap, key, default), do: get_in(mod.matrix(), [cap, "limits", key]) || default

  @doc "The integration capabilities a matrix gives (`otel_pull`, `otel_backfill`, `otel_federated`, `telemetry_sink`)."
  @spec capabilities(map()) :: [String.t()]
  def capabilities(matrix),
    do:
      for({cap, int} <- Enum.sort(@caps), (get_in(matrix, [cap, "signals"]) || []) != [], do: int)

  @doc "A matrix row: `signals` and optional vendor `limits` (string keys)."
  def row(signals, limits \\ %{}), do: %{"signals" => signals, "limits" => limits}

  # --- settings -----------------------------------------------------------------------------------------------------

  @doc """
  The install settings every observability kind shares (merged into its `config_schema/0` properties); a kind that
  exports also gets `signals`, the Ket data it is sent (`Ket.Integrations.Kinds.Otlp.signals_property/1`, 21 §5.1).
  """
  @spec config_properties(module()) :: map()
  def config_properties(mod) do
    pulled = Enum.uniq(signals(mod, "pull") ++ signals(mod, "backfill"))
    props = Map.merge(shared_properties(pulled), federated_property(signals(mod, "federated")))

    case Integrations.Kinds.Otlp.signals_property(signals(mod, "export")) do
      nil -> props
      prop -> Map.put(props, "signals", prop)
    end
  end

  defp federated_property([]), do: %{}

  defp federated_property(signals),
    do: %{
      "federated_signals" => %{
        "type" => "array",
        "title" => "Federated signals",
        "description" => "Asked live by obs.query without copying; empty: none",
        "items" => %{"type" => "string", "enum" => signals},
        "maxItems" => 3,
        "default" => signals
      }
    }

  defp shared_properties(pulled) do
    %{
      "env_id" => %{
        "type" => "string",
        "pattern" => "^env_[0-9a-z]{26}$",
        "title" => "Environment",
        "description" => "Where pulled data lands, for org and project installs"
      },
      "pull_signals" => %{
        "type" => "array",
        "title" => "Pulled signals",
        "items" => %{"type" => "string", "enum" => pulled},
        "maxItems" => 3,
        "default" => pulled
      },
      "services" => %{
        "type" => "array",
        "title" => "Only these services",
        "items" => %{"type" => "string", "minLength" => 1, "maxLength" => 256},
        "maxItems" => 100
      },
      "exclude_services" => %{
        "type" => "array",
        "title" => "Skip these services",
        "items" => %{"type" => "string", "minLength" => 1, "maxLength" => 256},
        "maxItems" => 100
      },
      "pull_filter" => %{
        "type" => "string",
        "title" => "Keep only",
        "maxLength" => 4096,
        "description" =>
          "KEX over every pulled or backfilled item, with the variables of a forward rule's filter: signal != \"logs\" || severity >= 13; a trace stays whole when one of its spans matches"
      },
      "interval_s" => %{
        "type" => "integer",
        "title" => "Pull every (seconds)",
        "minimum" => 15,
        "maximum" => 3600,
        "default" => 60
      },
      "overlap_s" => %{
        "type" => "integer",
        "title" => "Overlap (seconds)",
        "minimum" => 0,
        "maximum" => 3600,
        "default" => 120,
        "description" => "Re-read window for late data; duplicates are dropped"
      },
      "max_items_per_min" => %{
        "type" => "integer",
        "title" => "Items per minute",
        "minimum" => 100,
        "maximum" => 60_000,
        "default" => 60_000
      },
      "page_size" => %{
        "type" => "integer",
        "title" => "Page size",
        "minimum" => 1,
        "maximum" => 10_000
      },
      "timeout_s" => %{
        "type" => "integer",
        "title" => "Request timeout (seconds)",
        "minimum" => 1,
        "maximum" => 60,
        "default" => 15
      }
    }
  end

  defp setting(inst, key, default, %Range{first: lo, last: hi}) do
    case inst.config[key] do
      n when is_integer(n) and n >= lo and n <= hi -> n
      _ -> default
    end
  end

  @doc "The pull interval of an install in milliseconds."
  def interval_ms(inst), do: setting(inst, "interval_s", 60, 15..3600) * 1000

  @doc "The timeout of one request to the install's vendor in milliseconds."
  def timeout_ms(inst), do: setting(inst, "timeout_s", 15, 1..60) * 1000

  @doc "The signals install `inst` of `mod` pulls (its `pull_signals` within the matrix)."
  def pulled_signals(mod, inst) do
    allowed = signals(mod, "pull")
    wanted = inst.config["pull_signals"] || allowed
    Enum.filter(@signals, &(&1 in wanted and &1 in allowed))
  end

  @doc "The signals install `inst` of `mod` answers live queries for (its `federated_signals` within the matrix)."
  def federated_signals(mod, inst) do
    allowed = signals(mod, "federated")
    Enum.filter(allowed, &(&1 in (inst.config["federated_signals"] || allowed)))
  end

  @doc "`:ok`, or why the `pull_filter` of `config` cannot run."
  @spec check_filter(map()) :: :ok | {:error, String.t()}
  def check_filter(config) do
    case config["pull_filter"] do
      f when is_binary(f) and f != "" -> sink().check_filter(f)
      _ -> :ok
    end
  end

  @doc "Whether a service passes the install's `services` / `exclude_services` filter."
  def service?(inst, service) do
    only = inst.config["services"] || []
    (only == [] or service in only) and service not in (inst.config["exclude_services"] || [])
  end

  # --- guides -------------------------------------------------------------------------------------------------------

  @doc """
  The push guide of kind `key` (`mod`) for `signals` (21 §4.1): an OpenTelemetry Collector config and a Grafana
  Alloy config that fan the same data out to the vendor and to Ket's OTLP receiver at `endpoint` with `key` (a
  placeholder or a minted key), the SDK `OTEL_EXPORTER_OTLP_*` variables for dual shipping, and the vendor notes.
  """
  @spec guide(module(), String.t(), map() | nil, map()) :: map()
  def guide(mod, key, inst, %{endpoint: endpoint, key: token, signals: signals}) do
    vendor = mod.push_guide(inst, [])
    signals = Enum.filter(signals, &(&1 in signals(mod, "push")))
    %{"name" => vname} = col = vendor["collector"]
    alloy = vendor["alloy"]

    %{
      "kind" => key,
      "signals" => signals,
      "endpoint" => endpoint,
      "collector" => collector_yaml(col, endpoint, token, signals),
      "alloy" => alloy_config(alloy, endpoint, token, signals),
      "env" => %{
        "OTEL_EXPORTER_OTLP_ENDPOINT" => endpoint,
        "OTEL_EXPORTER_OTLP_PROTOCOL" => "http/protobuf",
        "OTEL_EXPORTER_OTLP_HEADERS" => "authorization=Bearer%20" <> token
      },
      "vendor_exporter" => vname,
      "notes" => vendor["notes"] || []
    }
  end

  defp collector_yaml(%{"name" => vname, "config" => vcfg}, endpoint, token, signals) do
    pipelines =
      Enum.map_join(signals, "", fn s ->
        "    #{s}:\n      receivers: [otlp]\n      exporters: [#{vname}, otlphttp/ket]\n"
      end)

    """
    receivers:
      otlp:
        protocols:
          grpc: {}
          http: {}
    exporters:
      #{vname}:
    #{yaml(vcfg, 2)}  otlphttp/ket:
        endpoint: #{endpoint}
        headers:
          authorization: "Bearer #{token}"
    service:
      pipelines:
    #{pipelines}\
    """
  end

  defp yaml(map, indent) do
    pad = String.duplicate("  ", indent)

    Enum.map_join(Enum.sort(map), "", fn
      {k, %{} = v} -> "#{pad}#{k}:\n" <> yaml(v, indent + 1)
      {k, v} -> "#{pad}#{k}: #{yaml_scalar(v)}\n"
    end)
  end

  defp yaml_scalar(v) when is_binary(v), do: Jason.encode!(v)
  defp yaml_scalar(v), do: to_string(v)

  defp alloy_config(%{"component" => comp, "body" => body}, endpoint, token, signals) do
    outputs =
      Enum.map_join(signals, "", fn s ->
        "    #{s} = [#{comp}.vendor.input, otelcol.exporter.otlphttp.ket.input]\n"
      end)

    """
    otelcol.receiver.otlp "default" {
      grpc {}
      http {}
      output {
    #{outputs}  }
    }

    #{comp} "vendor" {
    #{indent(body)}}

    otelcol.exporter.otlphttp "ket" {
      client {
        endpoint = #{Jason.encode!(endpoint)}
        headers  = { "authorization" = #{Jason.encode!("Bearer " <> token)} }
      }
    }
    """
  end

  defp indent(body),
    do: body |> String.split("\n", trim: true) |> Enum.map_join("", &("  " <> &1 <> "\n"))

  @doc "The vendor base URL of `inst` for a guide, or `example` without one."
  def base_url(nil, example), do: example
  def base_url(inst, example), do: String.trim_trailing(inst.config["base_url"] || example, "/")

  # --- runs ---------------------------------------------------------------------------------------------------------

  @doc """
  One import run of observability kind `mod` (its `sync/3`): `%{kind: :sync | :backfill, params, cursor}` →
  `{:ok, stats, cursor}` or `{:error, message}`. `opts`: `:now` (ms), `:sink`, `:sleep`.
  """
  @spec sync(module(), Ket.Integrations.Kind.install(), map(), keyword()) ::
          {:ok, map(), map()} | {:error, String.t()}
  def sync(mod, inst, args, opts \\ [])

  def sync(mod, inst, %{kind: :backfill, params: params} = args, opts) do
    with {:ok, env_id} <- Integrations.Imports.env_id(inst),
         {:ok, window} <- backfill_window(params) do
      backfill(mod, inst, env_id, window, args.cursor || %{}, ctx(mod, inst, opts))
    end
  end

  def sync(mod, inst, args, opts) do
    with {:ok, env_id} <- Integrations.Imports.env_id(inst) do
      pull(mod, inst, env_id, args.cursor || %{}, ctx(mod, inst, opts))
    end
  end

  defp ctx(mod, inst, opts) do
    interval = interval_ms(inst)

    %{
      mod: mod,
      now: Keyword.get_lazy(opts, :now, fn -> System.system_time(:millisecond) end),
      sink: Keyword.get_lazy(opts, :sink, &sink/0),
      sleep: Keyword.get(opts, :sleep, config(:sleep, &Process.sleep/1)),
      interval: interval,
      overlap: setting(inst, "overlap_s", 120, 0..3600) * 1000,
      budget:
        div(
          setting(inst, "max_items_per_min", 60_000, 100..60_000) * max(interval, 60_000),
          60_000
        ),
      page: setting(inst, "page_size", nil, 1..10_000)
    }
  end

  # Ket.Otel depends on Ket.Integrations, so the writer is looked up at run time (a boundary cycle otherwise)
  defp sink, do: config(:sink, Ket.Otel.Import)

  defp config(key, default),
    do: Keyword.get(Application.get_env(:ket, __MODULE__, []), key, default)

  defp page_size(c, cap),
    do:
      min(
        c.page || limit(c.mod, cap, "page_size", @default_page),
        limit(c.mod, cap, "page_size", 10_000)
      )

  defp max_range(c, cap), do: limit(c.mod, cap, "max_range_s", @default_max_range_s) * 1000

  # --- live pull ---

  defp pull(mod, inst, env_id, cursor, c) do
    state = cursor["pull"] || %{}

    start = %{
      "read" => 0,
      "written" => 0,
      "deduped" => 0,
      "rejected" => 0,
      "filtered" => 0,
      "pages" => 0
    }

    sigs = pulled_signals(mod, inst)
    # each signal gets its share of the run budget, so a busy one cannot starve the others
    share = div(c.budget, max(length(sigs), 1))

    result =
      Enum.reduce_while(sigs, {:ok, start, state}, fn sig, {:ok, st, state} ->
        pull_signal({inst, env_id, sig, cursor, %{c | budget: st["read"] + share}}, st, state)
      end)

    case result do
      {:ok, st, state} -> {:ok, st, Map.merge(cursor, %{"pull" => state, "pulled_at" => c.now})}
      error -> error
    end
  end

  defp pull_signal({_inst, _env_id, sig, _cursor, _c} = w, st, state) do
    with {next, {:ok, after_, state}} <- read_signal(w, st, state),
         do: {next, {:ok, filtered_out(st, after_, sig), state}}
  end

  # a signal of which the pull filter left nothing: most often a filter written for another signal
  defp filtered_out(st, after_, sig) do
    more = fn k -> (after_[k] || 0) - (st[k] || 0) end

    if more.("filtered") > 0 and more.("written") + more.("deduped") == 0,
      do: Map.update(after_, "filtered_out", [sig], &(&1 ++ [sig])),
      else: after_
  end

  defp read_signal({inst, env_id, sig, cursor, c}, st, state) do
    s = state[sig] || %{}
    last = s["to"] || c.now - c.interval
    floor = c.now - max_range(c, "pull")
    from = max(last - c.overlap, floor)
    # a cursor older than the pull range skips the gap: counted so the run shows it
    st = if last < floor, do: add(st, %{"skipped_ms" => floor - last}), else: st
    save = fn s2 -> save(inst, Map.put(cursor, "pull", Map.put(state, sig, s2))) end

    case windows({inst, env_id, sig, :pull, c, save}, from, c.now, s, st) do
      {:ok, st, s} -> {:cont, {:ok, st, Map.put(state, sig, s)}}
      # a 429 holds for the whole vendor; a spent share only ends this signal
      {:stop, %{"rate_limited" => true} = st, s} -> {:halt, {:ok, st, Map.put(state, sig, s)}}
      {:stop, st, s} -> {:cont, {:ok, st, Map.put(state, sig, s)}}
      {:error, _} = e -> {:halt, e}
    end
  end

  # reads [from, to) oldest first; a full page splits its window (down to @min_window)
  defp windows(w, from, to, s, st), do: window(w, from, to, 0, s, st)

  defp window({_inst, _env_id, _sig, _mode, c, _save} = w, from, to, depth, s, st) do
    cond do
      from >= to -> {:ok, st, s}
      st["read"] >= c.budget -> {:stop, Map.put(st, "budget_exhausted", true), s}
      true -> read_window(w, from, to, depth, s, st)
    end
  end

  defp read_window({inst, env_id, sig, mode, c, save} = w, from, to, depth, s, st) do
    req = %{signal: sig, from_ms: from, to_ms: to, limit: page_size(c, to_string(mode))}

    case apply(c.mod, mode, [inst, req, []]) do
      {:ok, %{full: true}} when to - from > @min_window and depth < @max_depth ->
        split(w, from, to, depth, s, st)

      {:partial, _msg} when to - from > @min_window and depth < @max_depth ->
        split(w, from, to, depth, s, st)

      {:ok, page} ->
        write_page({inst, env_id, sig, c}, page, from, to, st, s) |> saved(save, to)

      {:rate_limited, _ms} ->
        {:stop, Map.put(st, "rate_limited", true), s}

      {failed, msg} when failed in [:partial, :error] ->
        {:error, msg}
    end
  end

  defp split(w, from, to, depth, s, st) do
    mid = from + div(to - from, 2)

    with {:ok, st, s} <- window(w, from, mid, depth + 1, s, st),
         do: window(w, mid, to, depth + 1, s, st)
  end

  defp saved({:ok, st, s}, save, to) do
    s = Map.put(s, "to", to)
    save.(s)
    {:ok, st, s}
  end

  defp saved(other, _save, _to), do: other

  defp write_page({inst, env_id, sig, c}, page, from, to, st, s) do
    cut = if page.full or page[:truncated] == true, do: 1, else: 0
    st = add(st, %{"pages" => 1, "truncated" => cut})

    case write(c.sink, inst, env_id, sig, page, token(inst, sig, from, to)) do
      {:ok, stats} ->
        newest = max(s["newest"] || 0, page.newest_ms || 0)
        {:ok, add(st, stats), if(newest > 0, do: Map.put(s, "newest", newest), else: s)}

      {:error, msg} ->
        {:error, msg}
    end
  end

  defp write(_sink, _inst, _env_id, _sig, %{count: 0}, _token),
    do: {:ok, %{"read" => 0, "written" => 0}}

  defp write(sink, inst, env_id, sig, page, token),
    do: sink.write(inst, env_id, sig, page.request, token)

  @doc "The insert dedupe token of a page (21 §4.2): SHA-256 of the install, the signal and the page's window."
  @spec token(map(), String.t(), integer(), integer()) :: String.t()
  def token(inst, sig, from, to) do
    hash = :crypto.hash(:sha256, [inst.id, 0, sig, 0, "#{from}-#{to}"])
    "obs:" <> Base.encode16(binary_part(hash, 0, 16), case: :lower)
  end

  defp save(inst, cursor),
    do: if(inst.id, do: Integrations.merge_cursor(inst.id, own_cursor(cursor)), else: :ok)

  @doc "The keys of an install's cursor that import runs write."
  @spec own_cursor(map()) :: map()
  def own_cursor(cursor), do: Map.take(cursor, ~w(pull pulled_at backfill))

  defp add(a, b), do: Map.merge(a, b, fn _k, x, y -> x + y end)

  # --- backfill ---

  defp backfill_window(params) do
    with {:ok, from} <- iso_ms(params["from"]),
         {:ok, to} <- iso_ms(params["to"] || DateTime.to_iso8601(DateTime.utc_now())) do
      if from < to,
        do: {:ok, %{from: from, to: to, signals: params["signals"]}},
        else: {:error, "from must be before to"}
    end
  end

  defp iso_ms(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> {:ok, DateTime.to_unix(dt, :millisecond)}
      _ -> {:error, "from and to are ISO 8601 times"}
    end
  end

  defp iso_ms(_), do: {:error, "from is required (ISO 8601)"}

  defp backfill(mod, inst, env_id, w, cursor, c) do
    allowed = signals(mod, "backfill")
    sigs = Enum.filter(@signals, &(&1 in (w.signals || allowed) and &1 in allowed))
    key = "#{w.from}-#{w.to}-#{Enum.join(sigs, ",")}"
    prev = cursor["backfill"] || %{}
    state = if prev["key"] == key and prev["done"] != true, do: prev, else: %{"key" => key}
    start = Map.new(~w(read written deduped windows rate_limit_waits), &{&1, 0})
    run = {mod, inst, env_id, c, cursor}

    case Enum.reduce_while(sigs, {:ok, start, state}, &backfill_each(&1, &2, run, w)) do
      {:ok, st, state} -> {:ok, st, Map.put(cursor, "backfill", Map.put(state, "done", true))}
      {:stop, st, state} -> {:ok, st, Map.put(cursor, "backfill", state)}
      error -> error
    end
  end

  defp backfill_each(sig, {:ok, st, state} = acc, {mod, inst, env_id, c, cursor}, w) do
    if sig in (state["done_signals"] || []),
      do: {:cont, acc},
      else:
        {mod, inst, env_id, sig, c, cursor}
        |> backfill_signal(w, state, st)
        |> backfilled(sig, inst, cursor)
  end

  defp backfilled({:ok, st, state}, sig, inst, cursor) do
    state =
      state
      |> Map.update("done_signals", [sig], &[sig | &1])
      |> Map.drop(~w(below window_ms max_ms))

    save(inst, Map.put(cursor, "backfill", state))
    {:cont, {:ok, st, state}}
  end

  defp backfilled({:stop, st, state}, _sig, _inst, _cursor), do: {:halt, {:stop, st, state}}
  defp backfilled(error, _sig, _inst, _cursor), do: {:halt, error}

  # newest window first from `below` down to the floor (the range start, the vendor's retention, Ket's retention)
  defp backfill_signal({mod, _inst, env_id, sig, c, _cursor} = b, w, state, st) do
    floor = Enum.max([w.from, vendor_floor(mod, c.now), ket_floor(env_id, sig, c.now)])

    if w.to <= floor do
      {:ok, Map.put(st, "outside_retention", true), state}
    else
      below = min(state["below"] || w.to, w.to)
      size = state["window_ms"] || min(3_600_000, max_range(c, "backfill"))
      back_step(b, floor, below, size, 0, state, st)
    end
  end

  defp back_step(_b, floor, below, _size, _waits, state, st) when below <= floor,
    do: {:ok, st, state}

  defp back_step({_mod, inst, _env_id, sig, c, _cursor} = b, floor, below, size, waits, state, st) do
    from = max(below - size, floor)
    req = %{signal: sig, from_ms: from, to_ms: below, limit: page_size(c, "backfill")}

    case c.mod.backfill(inst, req, []) do
      {:ok, %{full: true}} when below - from > @min_window ->
        back_step(b, floor, below, max(div(size, 2), @min_window), waits, state, st)

      # windows stay under what the vendor did not finish, or every other query would be for nothing
      {:partial, _msg} when below - from > @min_window ->
        size = max(div(below - from, 2), @min_window)
        back_step(b, floor, below, size, waits, Map.put(state, "max_ms", size), st)

      {:ok, page} ->
        back_written(b, floor, {from, below, size, req.limit}, page, state, st)

      {:rate_limited, ms} when waits < @max_waits ->
        c.sleep.(min(ms || 1000 * Integer.pow(2, waits), @max_wait_ms))
        back_step(b, floor, below, size, waits + 1, state, add(st, %{"rate_limit_waits" => 1}))

      {:rate_limited, _} ->
        {:stop, Map.put(st, "rate_limited", true), state}

      {failed, msg} when failed in [:partial, :error] ->
        {:error, msg}
    end
  end

  defp back_written(
         {_mod, inst, env_id, sig, c, cursor} = b,
         floor,
         {from, below, size, limit},
         page,
         state,
         st
       ) do
    with {:ok, st, _s} <- write_page({inst, env_id, sig, c}, page, from, below, st, %{}) do
      size = resize(size, page, limit, state["max_ms"] || max_range(c, "backfill"))
      state = Map.merge(state, %{"signal" => sig, "below" => from, "window_ms" => size})
      save(inst, Map.put(cursor, "backfill", state))
      back_step(b, floor, from, size, 0, state, add(st, %{"windows" => 1}))
    end
  end

  # grow while pages stay under a quarter of the limit, never past the vendor's range
  defp resize(size, %{count: n}, limit, max) when n * 4 < limit, do: min(size * 2, max)
  defp resize(size, _page, _limit, _max), do: size

  defp vendor_floor(mod, now) do
    case limit(mod, "backfill", "retention_days", nil) do
      d when is_integer(d) -> now - d * 86_400_000
      _ -> 0
    end
  end

  defp ket_floor(env_id, sig, now) do
    kind = if sig == "metrics", do: "otel_metrics", else: "otel"
    default = if sig == "metrics", do: 90, else: 14

    days =
      case EnvConfig.fetch(env_id) do
        {:ok, cfg} -> (cfg.retention || %{})[kind] || default
        _ -> default
      end

    now - days * 86_400_000
  end

  # --- freshness ----------------------------------------------------------------------------------------------------

  @doc """
  The freshness of a pulling install (21 §4.2): `:ok`, `{:degraded, message}` when its newest pulled item is older
  than 3 × its interval, or `:skip` (not an observability kind, not pulling, or never pulled).
  """
  @spec freshness(module(), map(), non_neg_integer()) :: :ok | :skip | {:degraded, String.t()}
  def freshness(mod, i, now \\ System.system_time(:millisecond)) do
    pull = (i.cursor || %{})["pull"]

    with true <- kind?(mod) and "otel_pull" in (i.provides || []) and is_map(pull),
         newest when is_integer(newest) <- newest(pull) do
      age = now - newest
      limit = 3 * interval_ms(i)

      if age > limit,
        do:
          {:degraded,
           "the newest pulled item is #{div(age, 1000)} s old (limit #{div(limit, 1000)} s)"},
        else: :ok
    else
      nil -> if map_size(pull || %{}) > 0, do: {:degraded, "nothing pulled yet"}, else: :skip
      _ -> :skip
    end
  end

  defp newest(pull) do
    pull
    |> Map.values()
    |> Enum.map(&(is_map(&1) && &1["newest"]))
    |> Enum.filter(&is_integer/1)
    |> Enum.max(fn -> nil end)
  end

  # --- export -------------------------------------------------------------------------------------------------------

  @doc """
  Sends an OTLP/JSON export request of `signal` to install `inst` of `mod` in the vendor's format (`encode/3`):
  `:ok`, `{:retry, after_ms | nil}` (429, 502, 503, 504, transport errors, `encode/3`'s own) or `{:error, message}`, as
  `Ket.Integrations.Kinds.Otlp.post/3` answers.
  """
  @spec post(module(), map(), String.t(), map()) ::
          :ok | {:retry, non_neg_integer() | nil} | {:error, String.t()}
  def post(mod, inst, signal, req) do
    if signal in signals(mod, "export") do
      case mod.encode(inst, signal, req) do
        {:ok, wire} -> send_wire(inst, wire)
        failure -> failure
      end
    else
      :ok
    end
  end

  defp send_wire(inst, %{method: method, url: url, headers: headers, body: body} = wire) do
    opts = [
      timeout: config(:timeout, 10_000),
      allow_private: true,
      allow_hosts: Keyword.get(Application.get_env(:ket, Ket.Connectors, []), :allow_hosts, [])
    ]

    headers = if wire[:auth] == false, do: headers, else: headers ++ auth_headers(inst)

    case Ket.Egress.request(method, url, headers, body, opts) do
      {:ok, %{status: s}} when s in 200..299 ->
        :ok

      {:ok, %{status: s} = r} when s in [429, 502, 503, 504] ->
        {:retry, Integrations.Kinds.Otlp.retry_after(r.headers)}

      {:ok, %{status: s}} ->
        {:error, "HTTP #{s}"}

      {:error, {:blocked, r}} ->
        {:error, "blocked target (#{r})"}

      {:error, :invalid_url} ->
        {:error, "invalid endpoint"}

      {:error, :nxdomain} ->
        {:error, "nxdomain"}

      {:error, _} ->
        {:retry, nil}
    end
  end

  @doc "The auth and tenant headers of an install's credentials (`bearer_token`, or `username` + `password`)."
  def auth_headers(inst) do
    c = inst.credentials || %{}

    auth =
      cond do
        is_binary(c["bearer_token"]) ->
          [{"authorization", "Bearer " <> c["bearer_token"]}]

        is_binary(c["username"]) ->
          [{"authorization", "Basic " <> Base.encode64("#{c["username"]}:#{c["password"]}")}]

        true ->
          []
      end

    tenant =
      case inst.config["tenant"] do
        t when is_binary(t) -> [{"x-scope-orgid", t}]
        _ -> []
      end

    auth ++ tenant
  end

  @doc "`url` joined to the install's `base_url`."
  def url(inst, path), do: String.trim_trailing(inst.config["base_url"] || "", "/") <> path

  @doc "The OTLP/JSON request of `signal` built from normalized items (`Ket.Integrations.Obs.Otlp`)."
  defdelegate request(signal, items), to: Otlp
end
