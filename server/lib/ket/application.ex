defmodule Ket.Application do
  @moduledoc false
  use Application
  use Boundary, deps: [Ket.Boot, Ket.Cluster, Ket.Computed, Ket.Keys, Ket.Repo, Ket.Roles, KetWeb]

  @impl true
  def start(_type, _args) do
    Supervisor.start_link(children(Application.get_env(:ket, :boot, [])),
      strategy: :one_for_one,
      name: Ket.Supervisor
    )
  end

  @doc false
  # admin first: liveness must answer (and readiness report `migrations: pending`) while boot migrates
  def children(boot) do
    admin(boot) ++
      Ket.Boot.child_specs(boot) ++
      [Ket.Cluster] ++
      keys(boot) ++
      oban(boot) ++ Ket.Roles.child_specs(Keyword.fetch!(boot, :roles)) ++ public(boot)
  end

  # every node with an app DB inserts jobs; `jobs` nodes also run the queues and plugins (01 §7)
  defp oban(boot) do
    if boot[:app_db_url],
      do: [%{id: Oban, start: {__MODULE__, :start_oban, [:jobs in boot[:roles]]}}],
      else: []
  end

  @doc false
  # the repo module is known only once Ket.Repo has started
  def start_oban(jobs?) do
    repo = Ket.Repo.impl()

    Oban.start_link(
      repo: repo,
      engine:
        if(Ket.Repo.dialect(repo) == :postgres, do: Oban.Engines.Basic, else: Oban.Engines.Lite),
      notifier: Oban.Notifiers.PG,
      peer: Oban.Peers.Global,
      queues: if(jobs?, do: [webhooks: 20], else: []),
      plugins: if(jobs?, do: [Oban.Plugins.Lifeline, Oban.Plugins.Pruner], else: false)
    )
  end

  # last, so it stops first; every node with a request-serving role answers the public prefixes (01 §2.3)
  defp public(boot) do
    if Application.get_env(:ket, :start_public, true) and
         Enum.any?(boot[:roles], &(&1 in [:edge, :api, :ai])),
       do: [
         KetWeb.PathDispatch.child_spec(
           port: boot[:http_port],
           roles: boot[:roles],
           acceptors: boot[:http_acceptors],
           max_connections: boot[:http_max_connections]
         )
       ],
       else: []
  end

  # every role authenticates keys, so the cache is per node, not per role subtree; it loads after migrations
  defp keys(boot) do
    [
      {Phoenix.PubSub, name: Ket.PubSub},
      {Ket.Keys.Cache, load: boot[:app_db_url] != nil},
      Ket.Computed.Cache,
      KetWeb.Edge.ComputedStream
    ]
  end

  # tests exercise the plug directly; the listener would collide on the fixed port
  defp admin(boot) do
    if Application.get_env(:ket, :start_admin, true),
      do: [KetWeb.Admin.child_spec(boot[:admin_port])],
      else: []
  end
end
