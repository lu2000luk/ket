defmodule Ket.BootReadyTest do
  use ExUnit.Case, async: false

  @host System.get_env("KET_DEPS_HOST", "127.0.0.1")
  @ch "http://ket:ket@#{@host}:18123"

  # the test app already set the node-wide flag; start each test from "not migrated"
  setup do
    flag = :persistent_term.get({Ket.Boot, :migrated}, false)
    :persistent_term.erase({Ket.Boot, :migrated})
    on_exit(fn -> :persistent_term.put({Ket.Boot, :migrated}, flag) end)
  end

  defp free_port do
    {:ok, l} = :gen_tcp.listen(0, [])
    {:ok, port} = :inet.port(l)
    :gen_tcp.close(l)
    port
  end

  defp http_get(port, path) do
    {:ok, s} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
    :ok = :gen_tcp.send(s, "GET #{path} HTTP/1.0\r\n\r\n")
    {:ok, data} = :gen_tcp.recv(s, 0, 5_000)
    :gen_tcp.close(s)
    data
  end

  test "the admin listener starts first, so live answers while a later boot child blocks" do
    Application.put_env(:ket, :start_admin, true)
    on_exit(fn -> Application.put_env(:ket, :start_admin, false) end)

    port = free_port()

    [first | _] =
      children =
      Ket.Application.children(roles: [], admin_port: port, app_db_url: nil, ch_url: nil)

    assert Supervisor.child_spec(first, []).id == KetWeb.Admin

    blocker = %{id: :blocker, start: {Agent, :start_link, [fn -> Process.sleep(:infinity) end]}}
    test_pid = self()

    spawn_link(fn ->
      # a migration in progress: this start never returns
      send(test_pid, :started)
      Supervisor.start_link(Enum.take(children, 1) ++ [blocker], strategy: :one_for_one)
    end)

    assert_receive :started
    assert wait_live(port, 50) =~ "200"
    assert http_get(port, "/_health/ready") =~ "503"
  end

  defp wait_live(port, 0), do: http_get(port, "/_health/live")

  defp wait_live(port, n) do
    http_get(port, "/_health/live")
  rescue
    _ ->
      Process.sleep(100)
      wait_live(port, n - 1)
  catch
    _, _ ->
      Process.sleep(100)
      wait_live(port, n - 1)
  end

  test "a node that does not migrate is not ready until CH migrations are applied" do
    db = "fbo_boot_#{System.unique_integer([:positive])}"
    url = "#{@ch}/#{db}"
    boot = [roles: [:api], auto_migrate: true, app_db_url: nil, ch_url: url]
    on_exit(fn -> Ch.query!(drop_conn(), "DROP DATABASE IF EXISTS #{db}") end)

    refute Ket.Boot.migrated?(boot)

    refute Ket.Boot.migrated?(
             Keyword.put(boot, :roles, [:jobs, :api])
             |> Keyword.put(:auto_migrate, true)
           )

    Ket.CH.migrate(url, nil)
    assert Ket.Boot.migrated?(boot)
  end

  test "the app DB check reads Ecto's migration state (current test repo: nothing pending)" do
    # Ecto.Migrator queries from its own process, so share the sandbox connection on Postgres
    if Ket.Repo.impl() == Ket.Repo.PG do
      :ok = Ecto.Adapters.SQL.Sandbox.checkout(Ket.Repo.PG)
      Ecto.Adapters.SQL.Sandbox.mode(Ket.Repo.PG, {:shared, self()})
    end

    boot = [roles: [:api], auto_migrate: false, app_db_url: "file:ignored", ch_url: nil]
    assert Ket.Boot.migrated?(boot)
  end

  test "with_lock serializes concurrent migrators" do
    {:ok, agent} = Agent.start_link(fn -> 0 end)

    run = fn ->
      Ket.Boot.with_lock(fn ->
        Agent.update(agent, &(&1 + 1))
        Process.sleep(50)
        Agent.get(agent, & &1)
      end)
    end

    seen = 1..4 |> Enum.map(fn _ -> Task.async(run) end) |> Enum.map(&Task.await/1)
    assert Enum.sort(seen) == [1, 2, 3, 4]
  end

  defp drop_conn do
    {:ok, c} = Ch.start_link(hostname: @host, port: 18_123, username: "ket", password: "ket")
    c
  end
end
