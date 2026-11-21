defmodule Ket.Ingest.Warnings do
  @moduledoc """
  Ingestion warnings (02 §13, table `ingest_warnings` §7.6): the edge aggregates them per `(env, code, event)` per
  10 s window in ETS and this process (edge role) inserts the closed windows every 10 s, one RowBinary insert per
  flush (best effort, like the batcher's drop rows: a failed insert is counted, never retried, never logged with data).

  - Per-batch counts (the response `warnings`, consent drops, rejected events by code) are recorded with `event = ""`.
    The edge's own per-event checks (`future_timestamp`, `too_old`) and enrichment's (`bot_dropped`,
    `unknown_registry_value`) carry the event name and one sample per key and
    window: the stored event (uuid, ts, `usr_` id instead of the distinct ids, properties as stored), truncated to 2 KiB.
    Shortcut: properties are as the WAL stores them; env `pii_props` hashing applies to them once governance (02 §6.5
    step 8, #24) runs before the WAL. Consent-dropped events never give a sample.
  - A batch that fails decode or validation after its key was known (`malformed/2`) is one warning with the error code
    (`invalid_frame`, `payload_too_large`, `batch_too_large`, `unsupported_codec`, ...) and a sample that names the
    error only: the body is never stored.
  - Memory: at most `max_keys` (10,000) keys across open windows; a new key past it is not recorded
    (`[:ket, :ingest, :warnings, :overflow]`). Samples are ≤ 2 KiB, so the table stays under ~25 MiB.

  Codes in use: edge `future_timestamp`, `too_old`, `invalid_batch_id`, `name_too_long`, `distinct_id_too_long`,
  `consent_dropped`, `cookieless_unavailable`, `bot_dropped`, `unknown_registry_value`, `group_type_limit`; decoders `missing_distinct_id`, `string_truncated` (plan
  `value_truncated`), `properties_truncated` (plan `too_many_properties`), `depth_exceeded`, `key_too_long`,
  `invalid_session_id`, `invalid_event`, `invalid_timestamp`, `event_too_large`, `non_finite_float`,
  `timestamp_out_of_range`; batchers (direct rows) `batch_rejected`, `encode_failed`, `wal_corrupt`.

  Config `config :ket, #{inspect(__MODULE__)}`: `conn` (default `Ket.CH.Write`), `max_keys`.
  Telemetry `[:ket, :ingest, :warnings, :flush]` (`%{rows}`, `%{result: :ok | :error}`).
  """
  use GenServer

  alias Ket.Error

  @table :ket_ingest_warnings
  @window_ms 10_000
  @max_sample 2048
  @columns ~w(env_id ts code event count sample lib)
  @types ["UUID", "DateTime64(3, 'UTC')", "LowCardinality(String)"] ++
           ["LowCardinality(String)", "UInt32", "String", "LowCardinality(String)"]

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  defp config(name, default),
    do: Keyword.get(Application.get_env(:ket, __MODULE__, []), name, default)

  # --- recording (request process) -------------------------------------------------------------------------------

  @doc """
  Records the warnings of an appended batch: `events` as appended, `rejected` (`%{index, code}`), the counted
  `warnings` (`%{code => n}`) and `per_event` (`%{uuid => [code]}` of the edge's per-event checks and enrichment;
  `events` then also holds the events those dropped, for their name and sample).
  """
  @spec batch(String.t(), [Ket.Ingest.event()], [map()], map(), map()) :: :ok
  def batch(_env, _events, [], warnings, _per_event) when warnings == %{}, do: :ok

  def batch(env, events, rejected, warnings, per_event) do
    attributed = attribute(env, events, per_event)

    Enum.each(warnings, fn {code, n} ->
      rest = n - Map.get(attributed, code, 0)
      if rest > 0, do: record(env, code, "", rest)
    end)

    for {code, rs} <- Enum.group_by(rejected, & &1.code), do: record(env, code, "", length(rs))
    :ok
  end

  # per-event warnings of appended events (a consent-dropped event gives none): counts per code
  defp attribute(_env, _events, per_event) when per_event == %{}, do: %{}

  defp attribute(env, events, per_event) do
    for ev <- Enum.map(events, &plain/1),
        {:ok, codes} <- [Map.fetch(per_event, elem(ev, 7))],
        code <- codes,
        reduce: %{} do
      acc ->
        record(env, code, elem(ev, 0), 1, fn -> sample(env, ev) end)
        Map.update(acc, code, 1, &(&1 + 1))
    end
  end

  # the WAL form of an event with group columns (`Ket.Groups.enrich/2`)
  defp plain({ev, %{}}), do: ev
  defp plain(ev), do: ev

  @doc "Passes `result` through; a `%Ket.Error{}` of a known env is recorded as a malformed-batch warning."
  @spec malformed(result, String.t() | nil) :: result when result: term()
  def malformed({:error, %Error{code: code} = e} = result, env) when is_binary(env) do
    record(env, code, "", 1, fn -> Jason.encode!(%{error: code, message: e.message}) end)
    result
  end

  def malformed(result, _env), do: result

  @doc "Adds `n` to the `(env, code, event)` key of the current window; `sample` builds its sample on first use."
  @spec record(String.t(), atom() | String.t(), String.t(), pos_integer(), (-> binary()) | nil) ::
          :ok
  def record(env, code, event, n \\ 1, sample \\ nil) do
    key = {div(System.os_time(:millisecond), @window_ms), env, to_string(code), event}

    cond do
      :ets.member(@table, key) ->
        :ets.update_counter(@table, key, {2, n})

      :ets.info(@table, :size) >= config(:max_keys, 10_000) ->
        :telemetry.execute([:ket, :ingest, :warnings, :overflow], %{count: n}, %{env_id: env})

      :ets.insert_new(@table, {key, n, if(sample, do: truncate(sample.()), else: "")}) ->
        :ok

      true ->
        :ets.update_counter(@table, key, {2, n})
    end

    :ok
  end

  defp sample(env, ev) do
    {_name, ts, anon, app, _ses, _ctx, _consent, uuid, props, _, _, _, _, _} = ev
    user = if app, do: Ket.ID.derive_user(env, :app_user, app), else: anon_user(env, anon)

    Jason.encode!(%{
      uuid: Ecto.UUID.load!(uuid),
      ts: ts,
      user_id: user,
      properties: props && Jason.Fragment.new(props)
    })
  end

  defp anon_user(_env, nil), do: nil
  defp anon_user(env, anon), do: Ket.ID.derive_user(env, :anonymous, anon)

  @doc false
  # at a UTF-8 boundary when the text is UTF-8; JSON cut short stays a readable prefix
  def truncate(s) when byte_size(s) <= @max_sample, do: s
  def truncate(s), do: trim(binary_part(s, 0, @max_sample), 3)

  defp trim(s, 0), do: s

  defp trim(s, k) do
    if String.valid?(s), do: s, else: trim(binary_part(s, 0, byte_size(s) - 1), k - 1)
  end

  # --- reading (`ingest.list_warnings`) ---------------------------------------------------------------------------

  @doc """
  The warnings of `env_id` with `ts` in `[from, to)` (epoch ms), aggregated per `(code, event)`, most frequent first.
  `filters`: `from`, `to`, `limit`, optional `code` (list) and `event`. Opts: `database` (required), `conn`
  (default `Ket.CH.Read`).
  """
  @spec list(String.t(), map(), keyword()) :: {:ok, [map()]} | {:error, Error.t()}
  def list(env_id, filters, opts) do
    {:ok, bin} = Ket.ID.decode(env_id, "env")

    where =
      ["env_id = {env:UUID}", "ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC')"] ++
        ["ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')"] ++
        if(filters[:code], do: ["code IN {codes:Array(String)}"], else: []) ++
        if(filters[:event], do: ["event = {event:String}"], else: [])

    sql = """
    SELECT code, event, sum(count) AS n, min(ts), max(ts), argMaxIf(sample, ts, sample != '')
    FROM #{Keyword.fetch!(opts, :database)}.ingest_warnings
    WHERE #{Enum.join(where, " AND ")}
    GROUP BY code, event
    ORDER BY n DESC, code, event
    LIMIT {limit:UInt32}
    """

    params = %{
      "env" => Ecto.UUID.load!(bin),
      "from" => filters.from,
      "to" => filters.to,
      "codes" => filters[:code] || [],
      "event" => filters[:event] || "",
      "limit" => filters.limit
    }

    case Ch.query(Keyword.get(opts, :conn, Ket.CH.Read), sql, params, settings: [readonly: 2]) do
      {:ok, %Ch.Result{rows: rows}} ->
        {:ok,
         for [code, event, n, first, last, sample] <- rows do
           %{
             code: code,
             event: event,
             count: n,
             first_seen: iso(first),
             last_seen: iso(last),
             sample: sample
           }
         end}

      {:error, _} ->
        {:error, Error.new(:unavailable, "analytics store unavailable")}
    end
  catch
    :exit, _ -> {:error, Error.new(:unavailable, "analytics store unavailable")}
  end

  defp iso(%DateTime{} = t), do: DateTime.to_iso8601(t)
  defp iso(%NaiveDateTime{} = t), do: NaiveDateTime.to_iso8601(t) <> "Z"

  # --- flushing --------------------------------------------------------------------------------------------------

  @doc "Inserts the closed windows now (`all: true`: the open one too). Returns the rows written."
  @spec flush(keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def flush(opts \\ []), do: GenServer.call(__MODULE__, {:flush, opts[:all] == true}, 30_000)

  @doc false
  # removes and returns the rows of the closed windows (all of them with `all?`)
  def take(all?) do
    current = if all?, do: :infinity, else: div(System.os_time(:millisecond), @window_ms)
    spec = [{{{:"$1", :_, :_, :_}, :_, :_}, [{:<, :"$1", current}], [:"$_"]}]
    entries = :ets.select(@table, spec)
    for {key, _, _} <- entries, do: :ets.delete(@table, key)

    for {{w, env, code, event}, n, sample} <- entries,
        {:ok, bin} <- [Ket.ID.decode(env, "env")],
        do: [bin, DateTime.from_unix!(w * @window_ms, :millisecond), code, event, n, sample, ""]
  end

  @impl true
  def init(_opts) do
    Process.flag(:trap_exit, true)
    :ets.new(@table, [:named_table, :public, :set, write_concurrency: true])
    schedule()
    {:ok, nil}
  end

  @impl true
  def handle_call({:flush, all?}, _from, st), do: {:reply, insert(take(all?)), st}

  @impl true
  def handle_info(:flush, st) do
    insert(take(false))
    schedule()
    {:noreply, st}
  end

  def handle_info(_msg, st), do: {:noreply, st}

  @impl true
  def terminate(_reason, _st), do: insert(take(true))

  defp schedule, do: Process.send_after(self(), :flush, @window_ms)

  defp insert([]), do: {:ok, 0}

  defp insert(rows) do
    data = Ch.RowBinary.encode_rows(rows, @types)

    result =
      Ket.CH.insert_rowbinary("ingest_warnings", @columns, data,
        conn: config(:conn, Ket.CH.Write)
      )

    :telemetry.execute([:ket, :ingest, :warnings, :flush], %{rows: length(rows)}, %{
      result: if(result == :ok, do: :ok, else: :error)
    })

    with :ok <- result, do: {:ok, length(rows)}
  end
end
