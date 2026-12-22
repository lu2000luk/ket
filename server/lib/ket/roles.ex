defmodule Ket.Roles do
  @moduledoc """
  One supervision subtree per `KET_ROLES` role. Later steps add children to `children/1`.
  """
  use Boundary,
    deps: [
      Ket.AI,
      Ket.Cluster,
      Ket.Crashes,
      Ket.Flags,
      Ket.Shard,
      Ket.Scripts,
      Ket.Ingest,
      Ket.Krm,
      Ket.Otel,
      Ket.UserKV
    ],
    exports: []

  alias Ket.AI.Budgets.Global
  alias Ket.AI.Cache
  alias Ket.Crashes.Pipeline
  alias Ket.Crashes.Symbolizer
  alias Ket.Krm
  alias Ket.Otel.Forward
  alias Ket.Roles.{Keeper, Member}

  alias Ket.Ingest.{Geo, UA, WAL}
  alias Ket.Scripts.{Dispatch, Runtime}
  alias Ket.Scripts.Dispatch.WalConsumer

  @doc """
  Child specs for the given roles: one supervisor per role, `state` first so it starts before and stops after the
  roles that use the Shard. `:transient`: a role that crash-loops past its restart limit exits `:shutdown` and stays
  down (readiness `roles: :down`) instead of escalating to `Ket.Supervisor` and taking admin, Repo and the other
  roles with it. `Ket.Roles.Keeper` (last child) brings such a role back with backoff.
  """
  def child_specs(roles) do
    specs =
      for role <- Enum.sort_by(roles, &(&1 != :state)) do
        %{
          id: {:role, role},
          type: :supervisor,
          restart: :transient,
          start: {__MODULE__, :start_role, [role]}
        }
      end

    # tests stop and restart role subtrees themselves: the keeper would race them
    if Application.get_env(:ket, :start_role_keeper, true) and roles != [],
      do: specs ++ [Ket.Roles.Keeper],
      else: specs
  end

  @doc false
  # children at start, not at Application.start: they read `config :ket, :boot` after the stored instance settings
  # merged (Ket.Config.Instance), and a role restart picks up changed settings
  def start_role(role), do: Supervisor.start_link(children(role), strategy: :one_for_one)

  @doc """
  Restarts the role subtree `role` of `sup` now, running or not (`POST /_admin/roles/<role>/restart`), and resets
  its `Ket.Roles.Keeper` attempts. `{:error, :not_found}` when this node does not run the role.
  """
  @spec restart(atom(), Supervisor.supervisor()) :: :ok | {:error, term()}
  def restart(role, sup \\ Ket.Supervisor) do
    id = {:role, role}

    with :ok <- Supervisor.terminate_child(sup, id),
         {:ok, _pid} <- restart_child(sup, id) do
      Keeper.reset(role)
      :ok
    end
  end

  # the keeper's tick can restart the role between terminate and restart: it is up, which is what was asked
  defp restart_child(sup, id) do
    case Supervisor.restart_child(sup, id) do
      {:error, :running} -> {:ok, :running}
      {:error, {:already_started, pid}} -> {:ok, pid}
      other -> other
    end
  end

  @doc "Roles the keeper gave up on (liveness fails while any is listed)."
  @spec failed() :: [atom()]
  def failed, do: Keeper.failed()

  defp boot, do: Application.get_env(:ket, :boot, [])

  # the UA cache owner and the GeoIP loaders before the tables and WAL (02 §6.1); the hook WAL consumer of durable
  # event hooks and the OTel forwarders (21 §5.2) read this node's WAL with their own budgets (03 §10.1); the crash
  # batcher groups through the crash pipeline, whose issue writer starts first (06 §2.4)
  defp children(:edge),
    do:
      [UA | Geo.children()] ++
        [
          Ket.Ingest.Tables,
          Ket.Ingest.Warnings,
          Ket.Flags.StreamHub,
          Ket.Crashes.Janitor,
          Ket.Crashes.Alerts,
          Ket.Crashes.IssueWriter,
          Ket.Otel.Series
          | WAL.children(
              WalConsumer.budgeted(boot()) ++ [Forward.consumer(boot())],
              %{crash_occurrences: [prepare: &Pipeline.prepare/2]}
            )
        ]

  # UserKV keys persist per key, every other shard key in `shard_state` (Ket.UserKV.Store delegates); conversation
  # owners batch their `ai_conversations` rows through the writer (04 §9.2), so it starts before the shard
  defp children(:state),
    do: [
      Ket.AI.Conversations.Writer,
      {Ket.Shard, store: {Ket.UserKV.Store, []}},
      Ket.UserKV.Sweeper
    ]

  # the ket-symbolizer sidecar (06 §2.5.2)
  defp children(:jobs),
    do: [
      {Member, :jobs}
      | if(Symbolizer.enabled?(),
          do: [{Symbolizer.Supervisor, []}],
          else: []
        )
    ]

  # api and query serve from the shared endpoint and Repo: the member is their whole subtree, so the role shows as
  # running in `Ket.Cluster` (admin.status, the per-node rate limit shares) while this node runs it
  defp children(:query), do: [{Member, :query}]

  # the KRM self-monitor of this node (26 §10.1): idle until enabled in the instance settings
  defp children(:api) do
    if Krm.Local.enabled?(),
      do: [
        {Member, :api},
        {Krm.Local, cgroup_delegate: &Runtime.Cgroup.delegate/1}
      ],
      else: [{Member, :api}]
  end

  defp children(:scripts) do
    boot = Application.get_env(:ket, :boot, [])
    if Runtime.enabled?(), do: [{Runtime, boot}, {Dispatch, boot}], else: []
  end

  # the env AI snapshot, the idle upstream connections and the prompt-cache table of the proxy (04 §3.1, §4.3, §8),
  # target health and the decision cache (§7.5, §7.8), the spend counters (§10.1), the request row / body writer
  # (§12.2; `config :ket, Ket.AI.Observe, writer: false` leaves it out), the response cache (§8.7) and the
  # satisfaction writer with its judge tasks (§13.3)
  defp children(:ai) do
    writer =
      if Keyword.get(Application.get_env(:ket, Ket.AI.Observe, []), :writer, true),
        do: [Ket.AI.Observe.Writer],
        else: []

    # budgets and rate limits (§10.2, §10.3): the per-node limit state, and Valkey when KET_VALKEY_URL is set
    global = if Global.url(), do: [Global], else: []

    [
      {Member, :ai},
      Ket.AI.Snapshot,
      Ket.AI.Conns,
      Ket.AI.PromptCache,
      {Ket.AI.PromptCache, :rpm},
      Ket.AI.Router.Health,
      Ket.AI.Decide,
      Ket.AI.Spend,
      Ket.AI.Budgets.Concurrency
    ] ++
      global ++
      writer ++
      Cache.children() ++
      Ket.AI.Satisfaction.Writer.child_specs()
  end

  defp children(_role), do: []
end
