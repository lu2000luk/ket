defmodule Ket.Health do
  @moduledoc """
  Readiness checks behind `/_health/ready` (01 §12). Live is "the BEAM answers and no role gave up for good"
  (`KetWeb.Admin`, `Ket.Roles.failed/0`).

  A draining node (`Ket.Cluster.Drain`, SIGTERM) is not ready: check `draining`.

  Ready = boot migrations done, every role subtree up, app DB reachable, key snapshot loaded and fresh
  (`Ket.Keys.Cache.check/1`), each only when configured, plus the checks of this node's roles:

    * `edge`: the WAL is writable (running, not shedding, `Ket.Ingest.WAL.pressure/0`) and no batcher keeps failing
      (`Ket.Ingest.batcher_health/1`: work pending for over 120 s without a completed insert; the detail names
      the stuck tables, `{"events": "stuck"}`). A batcher counts as stuck only while the analytics write pool
      answers (`Ket.Analytics.ping/2`: a real per-table insert failure). An edge node does not check the read
      pool: the analytics database being down must not take ingest out of the load balancer, the WAL buffers it.
    * `api`, `query`, `jobs`: the analytics read pool answers (the check is named after the backend,
      `clickhouse`).
    * `jobs`: this node's Oban instance runs (`jobs`). Queue lag is not a readiness check (removing a node cannot
      drain a backlog); it is the `ket.oban.queue.depth` metric.
    * `state`: this node is a member of the `state` group (`Ket.Shard` ownership settled: the member process runs
      and the group lists this node).
    * `scripts`: at least one ready workerd process (`Ket.Scripts.Runtime.check/0`).

  A check returns `:ok` or `{:error, reason}`; an atom, string or map reason is served as the check's `details`.
  """
  use Boundary,
    deps: [
      Ket.Boot,
      Ket.Cluster,
      Ket.Keys,
      Ket.Repo,
      Ket.Analytics,
      Ket.Scripts,
      Ket.Ingest,
      Ket.Jobs
    ],
    exports: []

  alias Ket.Cluster.Drain
  alias Ket.Ingest.WAL
  alias Ket.Keys.Cache
  alias Ket.Scripts.Runtime

  @timeout 2_000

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
      # a draining node (SIGTERM, 08 §6) leaves the load balancer first
      {Drain.draining?(), [draining: fn -> {:error, :draining} end]},
      {true, [migrations: &migrations/0, roles: &roles/0]},
      {db?, [app_db: &app_db/0, keys: &Cache.check/0]},
      {Ket.Analytics.configured?(boot) and Enum.any?([:api, :query, :jobs], &(&1 in roles)),
       [{Ket.Analytics.backend(boot).name(), &analytics/0}]},
      {:edge in roles, [wal: &wal/0, batchers: &batchers/0]},
      {db? and :jobs in roles, [jobs: &jobs/0]},
      {:state in roles, [state: &state/0]},
      {:scripts in roles and Runtime.enabled?(), [workerd: &Runtime.check/0]}
    ]
  end

  @doc false
  # the stuck ingest batchers as a check result; not while the analytics database itself is unreachable (the WAL
  # buffers that)
  def batchers(health \\ Ket.Ingest.batcher_health(), ch_up? \\ &ch_write_up?/0) do
    case health do
      :ok ->
        :ok

      {:stuck, tables} ->
        if ch_up?.(), do: {:error, Map.new(tables, &{to_string(&1), "stuck"})}, else: :ok
    end
  end

  defp ch_write_up? do
    Ket.Analytics.ping(:write, 1_000) == :ok
  catch
    _, _ -> false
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
        # I/O-bound: all at once, so hung checks cost one timeout, not one each per scheduler
        max_concurrency: max(length(checks), 1),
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

  defp analytics, do: Ket.Analytics.ping(:read)

  @doc false
  # this node's Oban instance runs (config raises when it does not)
  def jobs do
    _ = Oban.config(Ket.Jobs.name())
    :ok
  end

  defp state do
    cond do
      Process.whereis(Ket.Shard.Member) == nil -> {:error, :not_started}
      node() in Ket.Cluster.members(:state) -> :ok
      true -> {:error, :not_member}
    end
  end
end
