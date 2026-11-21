defmodule Ket.Scripts.Observe.Writer do
  @moduledoc """
  The ClickHouse writer of `script_invocations` and `script_logs` (03 §14.1) and the store of captured ctx
  snapshots (03 §14.3), one per `scripts` node (a child of `Ket.Scripts.Dispatch`; `config :ket,
  Ket.Scripts.Observe, writer: false` leaves it out, as in tests that start their own).

  Rows arrive by cast (`push/3`) and are inserted as RowBinary every `flush_ms` (1 s) or at `max_rows` (10,000),
  one insert per table. A failed insert keeps its rows for the next flush; past `max_buffer` (100,000 rows per
  table) the oldest are dropped (`[:ket, :scripts, :observe, :dropped]`, `%{rows}`, `%{table, reason}`), as are
  pushes while the mailbox holds more than `max_queue` (10,000) messages, so a slow ClickHouse never grows memory
  without bound or slows dispatch. `filtered` invocations are counted in ETS per minute and flushed as one row
  per (env, script, version, deployment, hook, class) and minute, the count in `effects` (03 §14.1).

  A capture is masked (PII-tagged properties, unless the deployment holds `pii`), encoded and written to
  `Ket.Storage` when its push is handled. The per-env `capture_ok_rate` (`Ket.Scripts.Observe.Settings`) is cached
  here for 30 s; a miss answers 0 and loads it in this process, so dispatch never reads the app DB.

  Options: `conn` (default `Ket.CH.Write`), `flush_ms`, `max_rows`, `max_buffer`, `max_queue`; also read from
  `config :ket, Ket.Scripts.Observe`. Telemetry `[:ket, :scripts, :observe, :flush]` (`%{rows}`, `%{table,
  result}`).
  """
  use GenServer
  require Logger

  alias Ket.Scripts.Observe.{Redact, Settings}

  @filtered :ket_script_obs_filtered
  @envs :ket_script_obs_envs
  @pii :ket_script_obs_pii
  @ttl_ms 30_000
  @zero <<0::128>>

  @inv_columns ~w(env_id ts inv_id script_id version_id deployment_id hook hook_class runtime trigger_id user_id
    status error_name error_message error_frame wall_us queue_us cpu_us bridge_calls bridge_us effects attempt
    cold node proc log_lines ctx_ref request_id)
  @inv_types [
    "UUID",
    "DateTime64(3, 'UTC')",
    "UUID",
    "UUID",
    "UUID",
    "Nullable(UUID)",
    "LowCardinality(String)",
    "Int8",
    "Int8",
    "String",
    "Nullable(UUID)",
    "Int8",
    "LowCardinality(String)",
    "String",
    "String",
    "UInt32",
    "UInt32",
    "Nullable(UInt32)",
    "UInt16",
    "UInt32",
    "UInt16",
    "UInt8",
    "UInt8",
    "LowCardinality(String)",
    "UInt8",
    "UInt16",
    "String",
    "String"
  ]
  @log_columns ~w(env_id ts inv_id script_id version_id seq level message attrs)
  @log_types [
    "UUID",
    "DateTime64(3, 'UTC')",
    "UUID",
    "UUID",
    "UUID",
    "UInt16",
    "Int8",
    "String",
    "String"
  ]

  @classes %{"sync" => 1, "background" => 2, "durable" => 3}
  @statuses %{
    "ok" => 1,
    "error" => 2,
    "timeout" => 3,
    "rejected" => 4,
    "shed" => 5,
    "circuit_open" => 6,
    "killed" => 7,
    "filtered" => 8,
    "effect_rejected" => 9
  }
  @levels %{"debug" => 1, "info" => 2, "warn" => 3, "error" => 4}

  @defaults [flush_ms: 1_000, max_rows: 10_000, max_buffer: 100_000, max_queue: 10_000]

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def child_spec(opts),
    do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, shutdown: 15_000}

  @doc "Whether the writer runs on this node."
  @spec running?() :: boolean()
  def running?, do: Process.whereis(__MODULE__) != nil

  @doc "Queues an invocation row (or nil), its log lines and a capture (or nil). Drops them when overloaded."
  def push(row, logs, capture) do
    pid = Process.whereis(__MODULE__)
    max = config([], :max_queue)

    case pid && Process.info(pid, :message_queue_len) do
      {:message_queue_len, n} when n > max ->
        dropped(length(logs) + if(row, do: 1, else: 0), "script_invocations", :overload)

      {:message_queue_len, _} ->
        GenServer.cast(pid, {:push, row, logs, capture})

      _ ->
        :ok
    end

    :ok
  end

  @doc "Counts one `filtered` invocation in its minute (`key`: env_id, script_id, version_id, deployment_id, hook, hook_class)."
  def filtered(key) do
    k =
      {div(System.os_time(:second), 60), key.env_id, key.script_id, key.version_id,
       key.deployment_id, key.hook, key.hook_class}

    :ets.update_counter(@filtered, k, 1, {k, 0})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "The cached `capture_ok_rate` of `env_id` (0 while it loads)."
  @spec capture_ok_rate(String.t()) :: float()
  def capture_ok_rate(env_id) do
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(@envs, env_id) do
      [{_, rate, exp}] when exp > now ->
        rate

      found ->
        # one load in flight per env: the placeholder keeps the old rate meanwhile
        rate =
          case found do
            [{_, r, _}] -> r
            [] -> 0.0
          end

        if :ets.insert_new(@envs, {{:loading, env_id}}),
          do: GenServer.cast(__MODULE__, {:load, env_id})

        rate
    end
  rescue
    ArgumentError -> 0.0
  end

  @doc "Inserts everything buffered now (closed and open minutes of `filtered`). For tests and shutdown."
  @spec flush() :: :ok | {:error, term()}
  def flush, do: GenServer.call(__MODULE__, :flush_all, 30_000)

  # --- server ---------------------------------------------------------------------------------------------------

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    for t <- [@filtered, @envs, @pii],
        :ets.whereis(t) == :undefined,
        do: :ets.new(t, [:named_table, :public, :set, write_concurrency: true])

    Phoenix.PubSub.subscribe(Ket.PubSub, Settings.topic())
    st = %{opts: opts, invs: [], logs: [], n: 0}
    schedule(st)
    {:ok, st}
  end

  @impl true
  def handle_cast({:push, row, logs, capture}, st) do
    if capture, do: write_capture(row, capture)

    st = %{
      st
      | invs: if(row, do: [encode_inv(row) | st.invs], else: st.invs),
        logs: Enum.reduce(logs, st.logs, &[encode_log(&1) | &2]),
        n: st.n + length(logs) + if(row, do: 1, else: 0)
    }

    {:noreply, if(st.n >= config(st.opts, :max_rows), do: insert(st), else: st)}
  end

  def handle_cast({:load, env_id}, st) do
    rate =
      case Ket.Tenancy.get_environment(env_id) do
        nil -> 0.0
        env -> Settings.effective(env)["capture_ok_rate"]
      end

    :ets.insert(@envs, {env_id, rate, System.monotonic_time(:millisecond) + @ttl_ms})
    :ets.delete(@envs, {:loading, env_id})
    {:noreply, st}
  rescue
    e ->
      Logger.warning("script capture settings of #{env_id} unavailable: #{Exception.message(e)}")
      :ets.insert(@envs, {env_id, 0.0, System.monotonic_time(:millisecond) + 2_000})
      :ets.delete(@envs, {:loading, env_id})
      {:noreply, st}
  end

  @impl true
  def handle_call(:flush_all, _from, st) do
    st = st |> take_filtered(true) |> insert()
    {:reply, if(st.n == 0, do: :ok, else: {:error, :insert_failed}), st}
  end

  @impl true
  def handle_info(:flush, st) do
    st = st |> take_filtered(false) |> insert()
    schedule(st)
    {:noreply, st}
  end

  def handle_info({:script_obs_settings, env_id}, st) do
    :ets.delete(@envs, env_id)
    {:noreply, st}
  end

  def handle_info(_msg, st), do: {:noreply, st}

  @impl true
  def terminate(_reason, st), do: st |> take_filtered(true) |> insert()

  defp schedule(st), do: Process.send_after(self(), :flush, config(st.opts, :flush_ms))

  defp config(opts, name) do
    Keyword.get(opts, name) ||
      Keyword.get(Application.get_env(:ket, Ket.Scripts.Observe, []), name, @defaults[name])
  end

  defp conn(opts),
    do:
      Keyword.get(opts, :conn) ||
        Keyword.get(Application.get_env(:ket, Ket.Scripts.Observe, []), :conn, Ket.CH.Write)

  # --- inserts --------------------------------------------------------------------------------------------------

  defp insert(st) do
    {invs, ni} = insert_table(st, "script_invocations", @inv_columns, @inv_types, st.invs)
    {logs, nl} = insert_table(st, "script_logs", @log_columns, @log_types, st.logs)
    %{st | invs: invs, logs: logs, n: ni + nl}
  end

  defp insert_table(_st, _table, _cols, _types, []), do: {[], 0}

  defp insert_table(st, table, cols, types, rows) do
    ordered = Enum.reverse(rows)
    data = Ch.RowBinary.encode_rows(ordered, types)
    result = Ket.CH.insert_rowbinary(table, cols, data, conn: conn(st.opts))
    n = length(rows)

    :telemetry.execute([:ket, :scripts, :observe, :flush], %{rows: n}, %{
      table: table,
      result: if(result == :ok, do: :ok, else: :error)
    })

    if result == :ok do
      {[], 0}
    else
      max = config(st.opts, :max_buffer)
      if n > max, do: dropped(n - max, table, :buffer_full)
      kept = Enum.take(rows, max)
      {kept, length(kept)}
    end
  end

  defp dropped(n, table, reason),
    do:
      :telemetry.execute([:ket, :scripts, :observe, :dropped], %{rows: n}, %{
        table: table,
        reason: reason
      })

  defp take_filtered(st, all?) do
    current = if all?, do: :infinity, else: div(System.os_time(:second), 60)
    spec = [{{{:"$1", :_, :_, :_, :_, :_, :_}, :_}, [{:<, :"$1", current}], [:"$_"]}]

    entries =
      try do
        :ets.select(@filtered, spec)
      rescue
        ArgumentError -> []
      end

    for {k, _} <- entries, do: :ets.delete(@filtered, k)

    rows =
      for {{minute, env, script, version, dpl, hook, class}, n} <- entries do
        encode_inv(%{
          env_id: env,
          ts: DateTime.from_unix!(minute * 60),
          inv_id: nil,
          script_id: script,
          version_id: version,
          deployment_id: dpl,
          hook: hook,
          hook_class: class,
          runtime: "js",
          trigger_id: "",
          user_id: nil,
          status: "filtered",
          error_name: "",
          error_message: "",
          error_frame: "",
          wall_us: 0,
          queue_us: 0,
          cpu_us: nil,
          bridge_calls: 0,
          bridge_us: 0,
          effects: min(n, 65_535),
          attempt: 1,
          cold: false,
          node: Atom.to_string(node()),
          proc: 0,
          log_lines: 0,
          ctx_ref: "",
          request_id: ""
        })
      end

    %{st | invs: Enum.reverse(rows, st.invs), n: st.n + length(rows)}
  end

  defp encode_inv(r) do
    [
      uuid(r.env_id, "env"),
      r.ts,
      if(r.inv_id, do: uuid(r.inv_id, "inv"), else: Ket.ID.uuid7()),
      uuid(r.script_id, "scr"),
      uuid(r.version_id, "scv"),
      nullable(r.deployment_id, "dpl"),
      r.hook,
      Map.fetch!(@classes, r.hook_class),
      1,
      r.trigger_id |> to_string() |> binary_slice(0, 256),
      nullable(r.user_id, "usr"),
      Map.fetch!(@statuses, r.status),
      r.error_name,
      r.error_message,
      r.error_frame,
      min(r.wall_us, 4_294_967_295),
      min(r.queue_us, 4_294_967_295),
      r.cpu_us,
      min(r.bridge_calls, 65_535),
      min(r.bridge_us, 4_294_967_295),
      min(r.effects, 65_535),
      min(r.attempt, 255),
      if(r.cold, do: 1, else: 0),
      r.node,
      min(r.proc, 255),
      min(r.log_lines, 65_535),
      r.ctx_ref,
      r.request_id |> to_string() |> binary_slice(0, 256)
    ]
  end

  defp encode_log(l) do
    [
      uuid(l.env_id, "env"),
      DateTime.from_unix!(l.ts, :millisecond),
      uuid(l.inv_id, "inv"),
      uuid(l.script_id, "scr"),
      uuid(l.version_id, "scv"),
      l.seq,
      Map.fetch!(@levels, l.level),
      l.message,
      l.attrs
    ]
  end

  # ids that are not of the expected type (tests, hand-installed handlers) are stored as the zero UUID
  defp uuid(nil, _prefix), do: @zero

  defp uuid(id, prefix) do
    case Ket.ID.decode(id, prefix) do
      {:ok, bin} -> bin
      :error -> @zero
    end
  end

  defp nullable(nil, _prefix), do: nil

  defp nullable(id, prefix) do
    case uuid(id, prefix) do
      @zero -> nil
      bin -> bin
    end
  end

  # --- captures -------------------------------------------------------------------------------------------------

  defp write_capture(row, %{snapshot: snap} = c) do
    snap =
      if c.pii?,
        do: snap,
        else: Map.update!(snap, "ctx", &Redact.mask_pii(&1, pii_keys(c.project_id)))

    snap = Map.put(snap, "pii_masked", not c.pii?)

    with {:ok, json} <- Jason.encode(snap),
         {:ok, _} <- Ket.Storage.put(row.ctx_ref, json) do
      :ok
    else
      error ->
        :telemetry.execute([:ket, :scripts, :observe, :dropped], %{rows: 1}, %{
          table: "script-ctx",
          reason: :capture_failed
        })

        Logger.warning(
          "script ctx capture #{row.inv_id} not stored: #{inspect(elem_reason(error))}"
        )
    end
  end

  defp elem_reason({:error, r}) when is_atom(r), do: r
  defp elem_reason(_), do: :error

  @doc false
  # PII-tagged property keys of a project, cached for 30 s
  def pii_keys(project_id) do
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(@pii, project_id) do
      [{_, keys, exp}] when exp > now ->
        keys

      _ ->
        keys = project_id |> Ket.Events.pii_properties() |> Map.keys() |> MapSet.new()
        :ets.insert(@pii, {project_id, keys, now + @ttl_ms})
        keys
    end
  rescue
    _ -> MapSet.new()
  end
end
