defmodule Ket.RolesTest do
  # stops the application's role subtrees while it starts its own: role children register names
  use ExUnit.Case, async: false

  setup do
    ids = for {{:role, _} = id, _, _, _} <- Supervisor.which_children(Ket.Supervisor), do: id
    Enum.each(ids, &(:ok = Supervisor.terminate_child(Ket.Supervisor, &1)))
    on_exit(fn -> Enum.each(ids, &Supervisor.restart_child(Ket.Supervisor, &1)) end)
  end

  defp started(roles) do
    {:ok, sup} = Supervisor.start_link(Ket.Roles.child_specs(roles), strategy: :one_for_one)

    started =
      for {{:role, r}, pid, :supervisor, _} <- Supervisor.which_children(sup) do
        assert is_pid(pid)
        r
      end

    Supervisor.stop(sup)
    Enum.sort(started)
  end

  for role <- Ket.Config.roles() do
    test "role #{role} starts only its subtree" do
      assert started([unquote(role)]) == [unquote(role)]
    end
  end

  test "all starts every role" do
    assert started(Ket.Config.roles()) == Enum.sort(Ket.Config.roles())
  end

  test "state starts first; a role that gives up stays down without taking its parent along" do
    assert [{:role, :state}, {:role, :edge}] =
             Enum.map(Ket.Roles.child_specs([:edge, :state]), & &1.id)

    {:ok, sup} = Supervisor.start_link(Ket.Roles.child_specs([:jobs]), strategy: :one_for_one)
    [{_, role, _, _}] = Supervisor.which_children(sup)
    ref = Process.monitor(role)
    # a supervisor past its restart intensity exits :shutdown
    :sys.terminate(role, :shutdown)
    assert_receive {:DOWN, ^ref, :process, _, :shutdown}
    assert [{{:role, :jobs}, :undefined, :supervisor, _}] = Supervisor.which_children(sup)
    assert Process.alive?(sup)
    Supervisor.stop(sup)
  end

  test "the application starts the configured roles" do
    boot = Application.fetch_env!(:ket, :boot)
    ids = for {{:role, r}, _, _, _} <- Supervisor.which_children(Ket.Supervisor), do: r
    assert Enum.sort(ids) == Enum.sort(boot[:roles])
  end
end
