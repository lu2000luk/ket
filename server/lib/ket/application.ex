defmodule Ket.Application do
  @moduledoc false
  use Application
  use Boundary, deps: [Ket.Boot, Ket.Roles, KetWeb]

  @impl true
  def start(_type, _args) do
    boot = Application.get_env(:ket, :boot, [])

    children =
      Ket.Boot.child_specs(boot) ++
        Ket.Roles.child_specs(Keyword.fetch!(boot, :roles)) ++ admin(boot)

    Supervisor.start_link(children, strategy: :one_for_one, name: Ket.Supervisor)
  end

  # tests exercise the plug directly; the listener would collide on the fixed port
  defp admin(boot) do
    if Application.get_env(:ket, :start_admin, true),
      do: [KetWeb.Admin.child_spec(boot[:admin_port])],
      else: []
  end
end
