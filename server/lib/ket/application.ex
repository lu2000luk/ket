defmodule Ket.Application do
  @moduledoc false
  use Application
  use Boundary, deps: [Ket.Boot, Ket.Cluster, Ket.Keys, Ket.Roles, KetWeb]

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
      [Ket.Cluster] ++ keys(boot) ++ Ket.Roles.child_specs(Keyword.fetch!(boot, :roles))
  end

  # every role authenticates keys, so the cache is per node, not per role subtree; it loads after migrations
  defp keys(boot) do
    [
      {Phoenix.PubSub, name: Ket.PubSub},
      {Ket.Keys.Cache, load: boot[:app_db_url] != nil}
    ]
  end

  # tests exercise the plug directly; the listener would collide on the fixed port
  defp admin(boot) do
    if Application.get_env(:ket, :start_admin, true),
      do: [KetWeb.Admin.child_spec(boot[:admin_port])],
      else: []
  end
end
