defmodule Ket.Ingest.Warnings do
  @moduledoc """
  Ingestion warnings (02 §13, table `ingest_warnings` §7.6): the edge aggregates them per `(env, code, event)` per
  10 s window in ETS and this process (edge role) inserts the closed windows every 10 s, one RowBinary insert per
  flush (best effort, like the batcher's drop rows: a failed insert is counted, never retried, never logged with data).

  - Per-batch counts (the response `warnings`, consent drops, rejected events by code) are recorded with `event = ""`.
    The edge's own per-event checks (`future_timestamp`, `too_old`, `old_timestamp`) and enrichment's
    (`bot_dropped`, `blocked_event`, `pii_hashed`, `unknown_builtin`, ...) carry the event name, its `lib` (the
    `$lib` column, empty for events dropped before enrichment) and one sample per key and window: the stored event
    (uuid, ts and its property keys; no subject ids or property values, so the table holds no subject data),
    truncated to 2 KiB. Samples are of the governed event (`Ket.Ingest.Enrich`: PII hashed or dropped, IP removed). Consent-dropped events never give a
    sample. The key is `(env, code, event, lib)` per window.
  - While someone tails the env's `warnings` stream (`Ket.Ingest.Tail`), each recorded count is also published
    there as `%{code, event, lib, count, ts}`.
  - A batch that fails decode or validation after its key was known (`malformed/2`) is one warning with the error code
    (`invalid_frame`, `payload_too_large`, `batch_too_large`, `unsupported_codec`, ...) and a sample that names the
    error only: the body is never stored.
  - Memory: at most `max_keys` (10,000) keys across open windows; a new key past it is not recorded
    (`[:ket, :ingest, :warnings, :overflow]`). Past `max_env_keys` (1,000) keys of one env in a window, its new
    keys are counted under `event = "*"`, `lib = "*"`, so client-chosen names cannot crowd out other envs. Samples are ≤ 2 KiB, so the table stays under ~25 MiB.

  Codes in use: edge `future_timestamp`, `too_old`, `old_timestamp`, `invalid_batch_id`, `name_too_long`,
  `distinct_id_too_long`, `consent_dropped`, `dsr_suppressed`, `cookieless_unavailable`, `group_type_limit`,
  `group_type_unknown`, send permissions `event_forbidden`, `event_schema_violation`, `event_rate_limited` (with
  the event name and the reason as the sample); enrichment
  `bot_dropped`, `blocked_event`, `pii_hashed`, `unknown_builtin`, `missing_builtin_property`,
  `unknown_registry_value`, `invalid_device_id`, `invalid_session_id`; identity `identify_conflict`; decoders
  `missing_distinct_id`, `string_truncated` (plan `value_truncated`), `properties_truncated` (plan
  `too_many_properties`), `depth_exceeded`, `key_too_long`, `invalid_session_id`, `invalid_event`,
  `invalid_timestamp`, `event_too_large`, `non_finite_float`, `timestamp_out_of_range`; batchers (direct rows)
  `batch_rejected`, `encode_failed`, `wal_corrupt`; the OTLP receiver (`Ket.Otel`) `otel_series_limit` (event = the
  metric) and `otel_<reason>` (`otel_invalid_id`, `otel_too_many_items`, ...; event = the signal); the OTel
  forwarders (`Ket.Otel.Forward`) `otel_forward_dropped` (event = the reason: `lag`, `rejected`, `error`, `loop`, `unmatched`) and `otel_forward_no_destination`
  (nothing is stored and nothing is forwarded). The plan's names are aliases (`aliases/0`): a `code` filter of
  `ingest.list_warnings` with `value_truncated` also matches `string_truncated`; the stored names stay the ones
  the SDKs report.

  Config `config :ket, #{inspect(__MODULE__)}`: `conn` (default `:write`), `max_keys`, `max_env_keys`.
  Telemetry `[:ket, :ingest, :warnings, :flush]` (`%{rows}`, `%{result: :ok | :error}`).
  """
  use GenServer

  alias Ket.Error
  alias Ket.Ingest.Tail

  @table :ket_ingest_warnings
  @window_ms 10_000
  @max_sample 2048
  @columns ~w(env_id ts code event count sample lib)
  @types ["UUID", "DateTime64(3, 'UTC')", "LowCardinality(String)"] ++
           ["LowCardinality(String)", "UInt32", "String", "LowCardinality(String)"]
  # 02 §13 plan name => the code the decoders and SDKs use
  @aliases %{
    "value_truncated" => "string_truncated",
    "too_many_properties" => "properties_truncated"
  }
  @max_lib 64

  @doc "The 02 §13 code names that are stored under another (SDK-facing) name: `%{plan => stored}`."
  @spec aliases() :: %{String.t() => String.t()}
  def aliases, do: @aliases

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

    # a send-permission denial names its event and keeps the first reason as the sample
    for {{code, event}, [r | _] = rs} <- Enum.group_by(rejected, &{&1.code, &1[:event] || ""}) do
      sample = r[:message] && fn -> Jason.encode!(%{reason: r.message}) end
      record(env, code, event, length(rs), sample)
    end

    :ok
  end

  # per-event warnings of appended events (a consent-dropped event gives none): counts per code
  defp attribute(_env, _events, per_event) when per_event == %{}, do: %{}

  defp attribute(env, events, per_event) do
    for {ev, lib} <- Enum.map(events, &plain/1),
        {:ok, codes} <- [Map.fetch(per_event, elem(ev, 7))],
        code <- codes,
        reduce: %{} do
      acc ->
        record(env, code, elem(ev, 0), 1, fn -> sample(env, ev) end, lib)
        Map.update(acc, code, 1, &(&1 + 1))
    end
  end

  # the WAL form `{event, columns}` carries the promoted `lib`
  defp plain({ev, %{} = cols}), do: {ev, lib(cols[:lib])}
  defp plain(ev), do: {ev, ""}

  defp lib(l) when is_binary(l), do: binary_part(l, 0, min(byte_size(l), @max_lib))
  defp lib(_), do: ""

  @doc "Passes `result` through; a `%Ket.Error{}` of a known env is recorded as a malformed-batch warning."
  @spec malformed(result, String.t() | nil) :: result when result: term()
  def malformed({:error, %Error{code: code} = e} = result, env) when is_binary(env) do
    record(env, code, "", 1, fn -> Jason.encode!(%{error: code, message: e.message}) end)
    result
  end

  def malformed(result, _env), do: result

  @doc """
  Adds `n` to the `(env, code, event, lib)` key of the current window; `sample` builds its sample on first use.
  """
  @spec record(
          String.t(),
          atom() | String.t(),
          String.t(),
          pos_integer(),
          (-> binary()) | nil,
          String.t()
        ) :: :ok
  def record(env, code, event, n \\ 1, sample \\ nil, lib \\ "") do
    now = System.os_time(:millisecond)
    w = div(now, @window_ms)
    key = env_key({w, env, to_string(code), event, lib})

    # `take/1` can delete a closed window's key between the check and the update: the defaults recreate it
    cond do
      :ets.member(@table, key) ->
        :ets.update_counter(@table, key, {2, n}, {key, 0, ""})

      :ets.info(@table, :size) >= config(:max_keys, 10_000) ->
        :telemetry.execute([:ket, :ingest, :warnings, :overflow], %{count: n}, %{env_id: env})

      :ets.insert_new(@table, {key, n, if(sample, do: truncate(sample.()), else: "")}) ->
        :ets.update_counter(@table, {w, env}, {2, 1}, {{w, env}, 0})

      true ->
        :ets.update_counter(@table, key, {2, n}, {key, 0, ""})
    end

    tail(env, elem(key, 2), elem(key, 3), elem(key, 4), n, now)
  end

  # `{window, env}` rows count an env's keys per window: past the cap its new keys collapse into one per code
  defp env_key({w, env, code, _event, _lib} = key) do
    full? =
      case :ets.lookup(@table, {w, env}) do
        [{_, k}] -> k >= config(:max_env_keys, 1_000)
        [] -> false
      end

    if full? and not :ets.member(@table, key), do: {w, env, code, "*", "*"}, else: key
  end

  defp tail(env, code, event, lib, n, now) do
    if Tail.subscribed?(env, "warnings") do
      ts = now |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

      Tail.publish_rows(env, "warnings", [%{code: code, event: event, lib: lib, count: n, ts: ts}])
    end

    :ok
  end

  # no subject ids or property values: `ingest_warnings` is DSR-exempt (06 §5.6.2), the event itself is erasable
  defp sample(_env, ev) do
    {_name, ts, _anon, _app, _ses, _ctx, _consent, uuid, props, _, _, _, _, _} = ev

    Jason.encode!(%{uuid: Ecto.UUID.load!(uuid), ts: ts, property_keys: property_keys(props)})
  end

  defp property_keys(props) when is_binary(props) do
    case Jason.decode(props) do
      {:ok, %{} = m} -> Map.keys(m)
      _ -> []
    end
  end

  defp property_keys(_), do: []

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
  `filters`: `from`, `to`, `limit`, optional `code` (list; plan names match their stored aliases), `event` and
  `lib`. Each row has the `libs` it was seen from. Opts: `database` (required), `conn` (default `:read`).
  """
  @spec list(String.t(), map(), keyword()) :: {:ok, [map()]} | {:error, Error.t()}
  def list(env_id, filters, opts) do
    {:ok, bin} = Ket.ID.decode(env_id, "env")

    where =
      ["env_id = {env:UUID}", "ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC')"] ++
        ["ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')"] ++
        for {k, cond} <- [
              code: "code IN {codes:Array(String)}",
              event: "event = {event:String}",
              lib: "lib = {lib:String}"
            ],
            filters[k],
            do: cond

    sql = """
    SELECT code, event, sum(count) AS n, min(ts), max(ts), argMaxIf(sample, ts, sample != ''),
           arraySort(groupUniqArrayIf(20)(lib, lib != ''))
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
      "codes" => (filters[:code] || []) |> Enum.flat_map(&[&1 | List.wrap(@aliases[&1])]),
      "event" => filters[:event] || "",
      "lib" => filters[:lib] || "",
      "limit" => filters.limit
    }

    case Ket.Analytics.query({sql, params},
           conn: Keyword.get(opts, :conn, :read),
           settings: [readonly: 2]
         ) do
      {:ok, %Ket.Analytics.Result{rows: rows}} ->
        {:ok,
         for [code, event, n, first, last, sample, libs] <- rows do
           %{
             code: code,
             event: event,
             count: n,
             first_seen: iso(first),
             last_seen: iso(last),
             # nil: no row had a sample (DuckDB's filtered arg_max; ClickHouse's default is '')
             sample: sample || "",
             libs: libs
           }
         end}

      {:error, e} ->
        {:error, Error.ch_unavailable(__MODULE__, e)}
    end
  catch
    :exit, e -> {:error, Error.ch_unavailable(__MODULE__, {:exit, e})}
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
    spec = [{{{:"$1", :_, :_, :_, :_}, :_, :_}, [{:<, :"$1", current}], [:"$_"]}]
    entries = :ets.select(@table, spec)
    for {key, _, _} <- entries, do: :ets.delete(@table, key)
    :ets.select_delete(@table, [{{{:"$1", :_}, :_}, [{:<, :"$1", current}], [true]}])

    for {{w, env, code, event, lib}, n, sample} <- entries,
        {:ok, bin} <- [Ket.ID.decode(env, "env")],
        do: [bin, DateTime.from_unix!(w * @window_ms, :millisecond), code, event, n, sample, lib]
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
    data = Ket.Analytics.encode(rows, @types)

    result =
      Ket.Analytics.insert_encoded("ingest_warnings", data,
        columns: @columns,
        conn: config(:conn, :write)
      )

    :telemetry.execute([:ket, :ingest, :warnings, :flush], %{rows: length(rows)}, %{
      result: if(result == :ok, do: :ok, else: :error)
    })

    with :ok <- result, do: {:ok, length(rows)}
  end
end
