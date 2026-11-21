defmodule Ket.Health do
  @moduledoc """
  Readiness checks behind `/_health/ready` (01 §12). Live is "the BEAM answers and no role gave up for good"
  (`KetWeb.Admin`, `Ket.Roles.failed/0`).

  Ready = boot migrations done, every role subtree up, app DB reachable, key snapshot loaded and fresh
  (`Ket.Keys.Cache.check/1`), each only when configured, plus the checks of this node's roles:

    * `edge`: the WAL is writable (running, not shedding, `Ket.Ingest.WAL.pressure/0`) and no batcher keeps failing
      (`Ket.Health.Batchers`: 5 or more consecutive failed inserts of one table; the detail names the tables). An
      edge node does not check `Ket.CH.Read`: ClickHouse being down must not take ingest out of the load balancer,
      the WAL buffers it.
    * `api`, `query`, `jobs`: the ClickHouse read pool answers (`clickhouse`).
    * `jobs`: Oban runs and no job waits in `available` for more than 30 min (`jobs`; the `exports` queue is
      excluded, a backfill keeps it busy for hours by design).
    * `state`: this node is a member of the `state` group (`Ket.Shard` ownership settled: the member process runs
      and the group lists this node).
    * `scripts`: at least one ready workerd process (`Ket.Scripts.Runtime.check/0`).

  A check returns `:ok` or `{:error, reason}`; an atom, string or map reason is served as the check's `details`.
  """
  use Boundary,
    deps: [Ket.Boot, Ket.Cluster, Ket.Keys, Ket.Repo, Ket.CH, Ket.Scripts, Ket.Ingest, Ket.Jobs],
    exports: [Batchers]

  import Ecto.Query, only: [from: 2]

  alias Ket.Health.Batchers

  alias Ket.Ingest.WAL
  alias Ket.Keys.Cache
  alias Ket.Scripts.Runtime

  @timeout 2_000
  @jobs_lag_s 1_800
  @lag_exempt "exports"

  @doc "Named check functions for this node; each returns `:ok` or `{:error, reason}`."
  @spec checks() :: [{atom, (-> :ok | {:error, term})}]
  def checks do
    boot = Application.get_env(:ket, :boot, [])

    boot
    |> groups(Keyword.get(boot, :roles, []))
    |> Enum.flat_map(fn {on?, checks} -> if on?, do: checks, else: [] end)
  end

  # {enabled on this node?, checks}
  defp groups(boot, roles) do
    db? = boot[:app_db_url] != nil

    [
      {true, [migrations: &migrations/0, roles: &roles/0]},
      {db?, [app_db: &app_db/0, keys: &Cache.check/0]},
      {boot[:ch_url] != nil and Enum.any?([:api, :query, :jobs], &(&1 in roles)),
       [clickhouse: &clickhouse/0]},
      {:edge in roles, [wal: &wal/0, batchers: &Batchers.check/0]},
      {db? and :jobs in roles, [jobs: &jobs/0]},
      {:state in roles, [state: &state/0]},
      {:scripts in roles and Runtime.enabled?(), [workerd: &Runtime.check/0]}
    ]
  end

  defp migrations, do: if(Ket.Boot.migrated?(), do: :ok, else: {:error, :pending})

  @doc "Runs the checks concurrently, each bounded to #{@timeout} ms. Returns `{ready?, %{name => :ok | :down}}`."
  @spec ready([{atom, (-> :ok | {:error, term})}]) :: {boolean, %{atom => :ok | :down}}
  def ready(checks \\ checks()) do
    {ready?, results, _details} = report(checks)
    {ready?, results}
  end

  @doc "Like `ready/1`, plus `%{name => detail}` for the down checks that gave a JSON-safe reason."
  @spec report([{atom, (-> :ok | {:error, term})}]) ::
          {boolean, %{atom => :ok | :down}, %{atom => term}}
  def report(checks \\ checks()) do
    outcomes =
      checks
      |> Task.async_stream(fn {name, fun} -> {name, run(fun)} end,
        timeout: @timeout,
        on_timeout: :kill_task,
        zip_input_on_exit: true
      )
      |> Enum.map(fn
        {:ok, {name, result}} -> {name, result}
        {:exit, {{name, _fun}, _reason}} -> {name, {:down, :timeout}}
      end)

    results = Map.new(outcomes, fn {name, r} -> {name, if(r == :ok, do: :ok, else: :down)} end)
    details = for {name, {:down, d}} <- outcomes, d != nil, into: %{}, do: {name, d}
    {Enum.all?(results, &(elem(&1, 1) == :ok)), results, details}
  end

  defp run(fun) do
    case fun.() do
      :ok -> :ok
      {:error, reason} -> {:down, detail(reason)}
      _ -> {:down, nil}
    end
  rescue
    _ -> {:down, nil}
  catch
    :exit, _ -> {:down, nil}
  end

  # only plain values reach the response: an error struct can carry a URL or a query
  defp detail(r) when is_atom(r) or is_binary(r), do: r
  defp detail(%{__struct__: _}), do: nil
  defp detail(r) when is_map(r), do: r
  defp detail(_), do: nil

  defp roles do
    up? = fn {_id, pid, _type, _mods} -> is_pid(pid) end
    if Enum.all?(Supervisor.which_children(Ket.Supervisor), up?), do: :ok, else: {:error, :down}
  end

  defp app_db, do: with({:ok, _} <- Ket.Repo.query("SELECT 1"), do: :ok)

  defp wal, do: if(WAL.pressure() == :ok, do: :ok, else: {:error, :unwritable})

  defp clickhouse, do: with({:ok, _} <- Ch.query(Ket.CH.Read, "SELECT 1"), do: :ok)

  @doc false
  # Oban runs (config raises when it does not) and nothing waits too long in `available`
  def jobs(lag_s \\ @jobs_lag_s) do
    _ = Oban.config(Ket.Jobs.name())
    cutoff = DateTime.add(DateTime.utc_now(), -lag_s)

    late =
      Ket.Repo.one(
        from j in Oban.Job,
          where: j.state == "available" and j.scheduled_at < ^cutoff and j.queue != ^@lag_exempt,
          select: count(j.id)
      )

    if late == 0, do: :ok, else: {:error, %{late_jobs: late}}
  end

  defp state do
    cond do
      Process.whereis(Ket.Shard.Member) == nil -> {:error, :not_started}
      node() in Ket.Cluster.members(:state) -> :ok
      true -> {:error, :not_member}
    end
  end
end

defmodule Ket.Health.Batchers do
  @moduledoc """
  Tracks consecutive failed inserts per ingest batcher table from `[:ket, :ingest, :batcher, :insert]` (edge role
  subtree; the ETS table goes with it). A success resets the table's count; `check/0` is down once a table reaches
  `failing_after/0` consecutive failures and names it (`%{"events" => "failing"}`).
  """
  use GenServer

  @table :ket_health_batchers
  @failing_after 5
  @handler {__MODULE__, :insert}

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Consecutive failures after which a table counts as failing."
  def failing_after, do: @failing_after

  @doc "`:ok`, or `{:error, %{table => \"failing\"}}`; `:ok` when the tracker does not run."
  @spec check() :: :ok | {:error, map()}
  def check do
    failing =
      for {table, n} <- :ets.tab2list(@table), n >= @failing_after, into: %{} do
        {to_string(table), "failing"}
      end

    if failing == %{}, do: :ok, else: {:error, failing}
  rescue
    ArgumentError -> :ok
  end

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :public, :set, write_concurrency: true])
    :telemetry.attach(@handler, [:ket, :ingest, :batcher, :insert], &__MODULE__.handle/4, nil)
    {:ok, nil}
  end

  @impl true
  def terminate(_reason, _state), do: :telemetry.detach(@handler)

  @doc false
  # telemetry handler: one ETS write per insert attempt (batch level, not per event)
  def handle(_event, _measurements, %{table: table, result: :ok}, _),
    do: :ets.delete(@table, table)

  def handle(_event, _measurements, %{table: table}, _),
    do: :ets.update_counter(@table, table, 1, {table, 0})
end
