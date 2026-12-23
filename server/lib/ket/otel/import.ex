defmodule Ket.Otel.Import do
  @moduledoc """
  The writer of pulled and backfilled telemetry (21 §4.2, #397), the sink of `Ket.Integrations.Obs` runs: one page
  (an OTLP/JSON export request of one signal) goes through the receiver's normalization (`Ket.Otel.Normalize`: the
  limits, linking, the env's PII policy, DSR suppression; the per-metric series cap), is marked `source =
  import:<kind>` and `integration_id = <install>`, loses the items this install already stored (an anti-join on
  the stored keys inside the page's time range: spans `(trace_id, span_id)`, log records `(time_ns, service,
  trace_id, span_id, body)`, points `(name, series_hash, ts)`), and is inserted with the page's dedupe token. A
  retried page is a no-op on every backend (the token), an overlapping window writes only what is new (the
  anti-join).

  Pages are written directly, not through the edge WAL: a WAL batcher merges records into its own batches, so a
  page could not keep its token. When the anti-join read fails the page is written whole and the token still
  guards the retry.

  When a forward rule of the env takes pulled telemetry (`include_pulled`, 21 §5.2) the new items also go to the
  WAL for the forwarders (`Ket.Otel.Forward.pulled/2`).

  The install's `pull_filter` (KEX over a forward rule's variables) drops items before the anti-join: they count as
  `filtered`. Of a trace every span of the page stays when one matches. A filter that no longer compiles fails the
  page, so the pull's cursor stays before it.

  shortcut: the anti-join reads one statement per page with every trace id / metric name of the page as a bound
  array; split it into chunks if pages ever pass 10 000 items.
  """

  require Logger

  alias Ket.Error
  alias Ket.Flags.KIR.Eval
  alias Ket.Ingest.{EnvConfig, Rows}
  alias Ket.Otel
  alias Ket.Otel.Forward.{Item, Rule}
  alias Ket.Otel.{Normalize, Read, Settings}

  @signals %{"traces" => :traces, "logs" => :logs, "metrics" => :metrics}
  @tables %{"traces" => :otel_spans, "logs" => :otel_logs, "metrics" => :otel_metrics}
  # a page is bounded by the vendor's page size, not by the receiver's per-request limit
  @max_items 1_000_000

  @doc """
  Writes one page of `signal` pulled by install `inst` (`id`, `kind`) into `env_id`: `{:ok, %{"read", "written",
  "deduped", "rejected", "filtered"}}` or `{:error, message}`. `opts` (after `config :ket, Ket.Otel.Import`): `:conn` (the
  insert's, default `:write`), `:read_conn` (the anti-join's, default `:read`), `:database` (default the
  configured analytics database), `:source` (default `import:<kind>`; Railway's log import writes `railway`, #573).
  """
  @spec write(map(), String.t(), String.t(), map(), String.t(), keyword()) ::
          {:ok, map()} | {:error, String.t()}
  def write(inst, env_id, signal, request, token, opts \\ []) do
    opts = Keyword.merge(Application.get_env(:ket, __MODULE__, []), opts)

    with {:ok, filter} <- filter(Map.get(inst, :config) || %{}),
         {:ok, cfg} <- EnvConfig.fetch(env_id),
         {:ok, env} <- uuid(env_id, "env"),
         {:ok, int} <- uuid(inst.id, "int") do
      settings = cfg.otel |> Settings.effective() |> Map.put("max_items", @max_items)
      ctx = Otel.ctx(%{env_id: env_id, kind: :sk}, cfg, settings, :json)

      result =
        Otel.series(env_id, Normalize.run(Map.fetch!(@signals, signal), request, ctx), settings)

      Otel.warn(env_id, Map.fetch!(@signals, signal), result)

      marks = %{
        source: opts[:source] || "import:" <> inst.kind,
        integration_id: Ecto.UUID.dump!(int)
      }

      marked = Enum.map(result.entries, fn {k, c} -> {k, Map.merge(c, marks)} end)
      entries = keep(signal, marked, filter)
      fresh = fresh(signal, {env, int}, entries, opts)

      with :ok <- insert(signal, env_id, fresh, token, opts) do
        forward(cfg, env_id, fresh)

        {:ok,
         %{
           "read" => result.items,
           "written" => length(fresh),
           "deduped" => length(entries) - length(fresh),
           "rejected" => result.rejected,
           "filtered" => length(marked) - length(entries)
         }}
      end
    else
      {:error, %Error{message: m}} -> {:error, m}
      {:error, m} when is_binary(m) -> {:error, m}
    end
  end

  @doc "`:ok`, or why `src` is not a filter of pulled items."
  @spec check_filter(String.t()) :: :ok | {:error, String.t()}
  def check_filter(src) do
    case Rule.compile_filter(src) do
      {:ok, _} -> :ok
      {:error, %Error{message: m}} -> {:error, "pull_" <> m}
    end
  end

  defp filter(%{"pull_filter" => src}) when is_binary(src) and src != "" do
    with {:error, %Error{message: m}} <- Rule.compile_filter(src),
         do:
           {:error,
            "nothing was imported: this version of Ket cannot read the integration's pull_filter (pull_#{m}). Correct it, or clear it to keep every item (integrations.update, config.pull_filter); the next run continues where this one stopped"}
  end

  defp filter(_config), do: {:ok, nil}

  defp keep(_signal, entries, nil), do: entries

  # shortcut: a trace is decided by its spans in this page; one that spans two pages can lose the spans of the page
  # without a match, look the other page's up in otel_spans if that ever matters
  defp keep("traces", entries, kir) do
    kept = for {_, c} = e <- entries, keep?(kir, e), into: MapSet.new(), do: c.trace_id
    Enum.filter(entries, fn {_, c} -> MapSet.member?(kept, c.trace_id) end)
  end

  defp keep(_signal, entries, kir), do: Enum.filter(entries, &keep?(kir, &1))

  defp keep?(kir, entry) do
    item = Item.new(entry, false)
    Eval.eval_condition(kir, Item.vars(item), unit: item.trace_id) == {:ok, true}
  end

  defp uuid(id, prefix) do
    with {:ok, bin} <- Ket.ID.decode(id, prefix), {:ok, u} <- Ecto.UUID.load(bin) do
      {:ok, u}
    else
      _ -> {:error, "invalid #{prefix} id"}
    end
  end

  defp forward(%{forward: %{pulled: true}}, env_id, fresh), do: Otel.Forward.pulled(env_id, fresh)
  defp forward(_cfg, _env_id, _fresh), do: :ok

  defp insert(_signal, _env_id, [], _token, _opts), do: :ok

  defp insert(signal, env_id, entries, token, opts) do
    table = Map.fetch!(@tables, signal)
    {_n, data} = Rows.encode(table, env_id, entries)

    ref = if db = opts[:database], do: "#{db}.#{table}", else: table

    case Ket.Analytics.insert_encoded(ref, data,
           columns: Rows.columns(table),
           conn: Keyword.get(opts, :conn, :write),
           settings: Rows.settings(table),
           token: token
         ) do
      :ok ->
        :ok

      {:error, e} ->
        Logger.warning("obs import into #{table} failed: #{inspect(e)}")
        {:error, "the analytics database did not take the page"}
    end
  end

  # --- the anti-join ---

  # the page's entries minus duplicates inside it and the keys this install already stored
  defp fresh(_signal, _ids, [], _opts), do: []

  defp fresh(signal, ids, entries, opts) do
    entries = Enum.uniq_by(entries, &key(signal, &1))

    with {:ok, db} <- Read.database(opts),
         {:ok, rows} <-
           Read.run(
             [conn: Keyword.get(opts, :read_conn, :read)],
             statement(signal, {ids, db}, entries)
           ) do
      stored = MapSet.new(rows, &stored_key(signal, &1))
      Enum.reject(entries, &MapSet.member?(stored, key(signal, &1)))
    else
      {:error, e} ->
        Logger.warning("obs import anti-join failed, writing the page whole: #{inspect(e)}")
        entries
    end
  end

  defp key("traces", {_, c}), do: {c.trace_id, c.span_id}
  defp key("logs", {_, c}), do: {c.time_ns, c.service_name, c.trace_id, c.span_id, c.body}
  defp key("metrics", {_, c}), do: {c.name, c.series_hash, c.ts}

  defp stored_key("traces", [t, s]), do: {t, s}
  defp stored_key("logs", [ns, svc, t, s, body]), do: {int(ns), svc, t, s, body}
  defp stored_key("metrics", [name, hash, ts]), do: {name, int(hash), int(ts)}

  defp int(n) when is_integer(n), do: n
  defp int(s) when is_binary(s), do: String.to_integer(s)

  @doc """
  The anti-join statement of a page of `signal` (`{{env_uuid, integration_uuid}, db}`, the page's entries), for the
  per-dialect goldens: the stored keys of the install's rows in the page's time range.
  """
  @spec statement(String.t(), {{String.t(), String.t()}, String.t()}, [{atom(), map()}]) :: map()
  def statement(signal, {{env, int}, db}, entries) do
    cols = Enum.map(entries, &elem(&1, 1))
    {from, to} = cols |> Enum.map(& &1.ts) |> Enum.min_max()
    params = %{"env" => env, "int" => int, "from" => from, "to" => to}
    where = "env_id = {env:UUID} AND integration_id = {int:UUID} AND #{range()}"

    {sql, extra} =
      case signal do
        "traces" ->
          {"""
           SELECT trace_id, span_id FROM #{db}.otel_spans
           WHERE #{where} AND trace_id IN {ids:Array(String)}
           """, %{"ids" => cols |> Enum.map(& &1.trace_id) |> Enum.uniq()}}

        "logs" ->
          {"""
           SELECT toString(time_ns), service_name, trace_id, span_id, body FROM #{db}.otel_logs
           WHERE #{where}
           """, %{}}

        "metrics" ->
          {"""
           SELECT name, toString(series_hash), toUnixTimestamp64Milli(ts) FROM #{db}.otel_metrics
           WHERE #{where} AND name IN {names:Array(String)}
           """, %{"names" => cols |> Enum.map(& &1.name) |> Enum.uniq()}}
      end

    %{sql: sql, params: Map.merge(params, extra), settings: []}
  end

  defp range,
    do:
      "ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts <= fromUnixTimestamp64Milli({to:Int64}, 'UTC')"
end
