defmodule Ket.RolesTest do
  # stops the application's role subtrees while it starts its own: role children register names
  use ExUnit.Case, async: false

  alias Ket.Ops.Admin.Health
  alias Ket.Roles.Keeper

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

  # admin.status reads Ket.Cluster: a node running api, query, ai and jobs listed them as "not running"
  test "api, query, ai and jobs are in their cluster group while their subtree runs" do
    roles = [:api, :query, :ai, :jobs]
    {:ok, sup} = Supervisor.start_link(Ket.Roles.child_specs(roles), strategy: :one_for_one)
    for r <- roles, do: assert(node() in Ket.Cluster.members(r), "#{r} not in its group")

    {:ok, status} = Health.run(nil, %{}, checks: [])

    for r <- roles,
        do: assert(status.cluster.roles[to_string(r)] == [to_string(node())])

    Supervisor.stop(sup)
    # pg has seen the members go
    _ = :sys.get_state(Ket.Cluster)
    for r <- roles, do: refute(node() in Ket.Cluster.members(r))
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

  defp role_sup(role) do
    child = %{
      id: {:role, role},
      type: :supervisor,
      restart: :transient,
      start: {Supervisor, :start_link, [[], [strategy: :one_for_one]]}
    }

    start_supervised!(%{
      id: :role_sup,
      type: :supervisor,
      start: {Supervisor, :start_link, [[child], [strategy: :one_for_one]]}
    })
  end

  defp role_pid(sup, role),
    do: sup |> Supervisor.which_children() |> List.keyfind({:role, role}, 0) |> elem(1)

  test "the keeper restarts a role that gave up, and fails it after max attempts" do
    sup = role_sup(:jobs)
    test = self()

    keeper =
      start_supervised!(
        {Ket.Roles.Keeper,
         sup: sup,
         name: :keeper_test,
         check_ms: :infinity,
         backoff_ms: [0],
         max_attempts: 1,
         on_failed: fn -> send(test, :gave_up) end}
      )

    tick = fn ->
      send(keeper, :tick)
      :sys.get_state(keeper)
    end

    :ok = Supervisor.terminate_child(sup, {:role, :jobs})
    tick.()
    assert is_pid(role_pid(sup, :jobs))
    assert Keeper.failed(keeper) == []

    :ok = Supervisor.terminate_child(sup, {:role, :jobs})
    tick.()
    assert role_pid(sup, :jobs) == :undefined
    assert Keeper.failed(keeper) == [:jobs]

    # giving up stops the node (KET_STOP_ON_ROLE_FAILURE) so its restart policy starts a fresh BEAM
    assert_received :gave_up

    # an explicit restart brings it back and clears the failed mark
    assert :ok = Ket.Roles.restart(:jobs, sup)
    Keeper.reset(:jobs, keeper)
    assert is_pid(role_pid(sup, :jobs))
    assert Keeper.failed(keeper) == []
    assert {:error, :not_found} = Ket.Roles.restart(:edge, sup)
  end

  test "an explicit restart that races the keeper's restart still succeeds" do
    sup = role_sup(:api)

    # what the keeper's tick does between restart/2's terminate and restart: the role is already running again
    :ok = Supervisor.terminate_child(sup, {:role, :api})
    {:ok, _} = Supervisor.restart_child(sup, {:role, :api})
    assert {:error, :running} = Supervisor.restart_child(sup, {:role, :api})
    assert :ok = Ket.Roles.restart(:api, sup)
    assert is_pid(role_pid(sup, :api))
  end

  test "the keeper waits out the backoff before restarting" do
    sup = role_sup(:query)

    keeper =
      start_supervised!(
        {Ket.Roles.Keeper,
         sup: sup, name: :keeper_wait, check_ms: :infinity, backoff_ms: [3_600_000]}
      )

    :ok = Supervisor.terminate_child(sup, {:role, :query})
    send(keeper, :tick)
    :sys.get_state(keeper)
    assert role_pid(sup, :query) == :undefined
  end

  test "the keeper is off in tests and its failed list is empty when it does not run" do
    refute Enum.any?(Ket.Roles.child_specs([:jobs]), &(&1 == Ket.Roles.Keeper))
    assert Ket.Roles.failed() == []
  end

  test "the application starts the configured roles" do
    boot = Application.fetch_env!(:ket, :boot)
    ids = for {{:role, r}, _, _, _} <- Supervisor.which_children(Ket.Supervisor), do: r
    assert Enum.sort(ids) == Enum.sort(boot[:roles])
  end
end
