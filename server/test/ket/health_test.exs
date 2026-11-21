defmodule Ket.HealthTest do
  use ExUnit.Case, async: true
  import Plug.Test

  alias Ket.Health.Batchers

  alias KetWeb.Admin

  defp get(path, checks) do
    conn = :get |> conn(path) |> Admin.call(Admin.init(checks: checks))
    {conn.status, Jason.decode!(conn.resp_body)}
  end

  test "live needs no dependency" do
    assert {200, %{"status" => "live"}} = get("/_health/live", down: fn -> {:error, :x} end)
  end

  test "ready is 200 when every check passes" do
    assert {200, %{"status" => "ready", "checks" => %{"db" => "ok"}}} =
             get("/_health/ready", db: fn -> :ok end)
  end

  test "ready is 503 naming each dependency that is down, raising, exiting or slow" do
    checks = [
      ok: fn -> :ok end,
      err: fn -> {:error, :econnrefused} end,
      raises: fn -> raise "boom" end,
      exits: fn -> exit(:noproc) end,
      slow: fn -> Process.sleep(:infinity) end
    ]

    assert {503, %{"status" => "unavailable", "checks" => c}} = get("/_health/ready", checks)

    assert c == %{
             "ok" => "ok",
             "err" => "down",
             "raises" => "down",
             "exits" => "down",
             "slow" => "down"
           }
  end

  test "ready carries the reason of a down check as details" do
    assert {503, body} =
             get("/_health/ready",
               ok: fn -> :ok end,
               batchers: fn -> {:error, %{"events" => "failing"}} end,
               state: fn -> {:error, :not_member} end,
               opaque: fn -> {:error, {:econnrefused, ~c"x"}} end
             )

    assert body["details"] == %{"batchers" => %{"events" => "failing"}, "state" => "not_member"}
    assert body["checks"]["opaque"] == "down"
  end

  test "a batcher that keeps failing is unhealthy, named by table, until an insert succeeds" do
    # the edge role of the test app runs the tracker
    assert Process.whereis(Ket.Health.Batchers)
    table = :"health_test_#{System.unique_integer([:positive])}"

    insert =
      &:telemetry.execute([:ket, :ingest, :batcher, :insert], %{rows: 1, bytes: 1}, %{
        table: table,
        result: &1
      })

    name = Atom.to_string(table)

    for _ <- 2..Batchers.failing_after(), do: insert.(:error)
    refute match?({:error, %{^name => _}}, Batchers.check())

    insert.(:error)
    assert {:error, %{^name => "failing"}} = Batchers.check()

    insert.(:ok)
    refute match?({:error, %{^name => _}}, Batchers.check())
  end

  test "live is 503 naming the roles the keeper gave up on" do
    conn = :get |> conn("/_health/live") |> Admin.call(Admin.init(failed: fn -> [:edge] end))
    assert conn.status == 503
    assert Jason.decode!(conn.resp_body) == %{"status" => "failed", "roles" => ["edge"]}
  end

  test "metrics serve Prometheus text with the Op metrics" do
    :telemetry.execute([:ket, :op, :stop], %{duration: 1_000}, %{op: "health.test", ok: true})
    conn = :get |> conn("/metrics") |> Admin.call(Admin.init([]))
    assert conn.status == 200
    assert conn |> Plug.Conn.get_resp_header("content-type") |> hd() =~ "text/plain"
    assert conn.resp_body =~ ~s(ket_op_calls_total{)
    assert conn.resp_body =~ ~s(op="health.test")
  end

  test "role restart: loopback only, known roles only" do
    me = self()

    restart = fn role ->
      send(me, {:restarted, role})
      :ok
    end

    post = fn path, ip, r ->
      conn = :post |> conn(path) |> Map.put(:remote_ip, ip)
      conn = Admin.call(conn, Admin.init(restart: r))
      {conn.status, Jason.decode!(conn.resp_body)}
    end

    assert {200, %{"status" => "restarted", "role" => "edge"}} =
             post.("/_admin/roles/edge/restart", {127, 0, 0, 1}, restart)

    assert_receive {:restarted, :edge}
    assert {403, _} = post.("/_admin/roles/edge/restart", {10, 0, 0, 5}, restart)
    assert {404, _} = post.("/_admin/roles/bogus/restart", {127, 0, 0, 1}, restart)

    assert {404, _} =
             post.("/_admin/roles/ai/restart", {0, 0, 0, 0, 0, 0, 0, 1}, fn _ ->
               {:error, :not_found}
             end)

    refute_received {:restarted, _}
  end

  test "default checks pass in the test app (roles up, migrations done)" do
    assert {true, _} = Ket.Health.ready()
  end

  test "/_admin/config dumps the boot config redacted, to loopback only" do
    config = [
      roles: [:edge, :state],
      secret_key_base: String.duplicate("q", 64),
      ch_url: "http://ket:hunter2@ch:8123/ket"
    ]

    get = fn ip ->
      conn = :get |> conn("/_admin/config") |> Map.put(:remote_ip, ip)
      conn = Admin.call(conn, Admin.init(config: config))
      {conn.status, conn.resp_body}
    end

    assert {200, body} = get.({127, 0, 0, 1})
    refute body =~ "hunter2"
    refute body =~ String.duplicate("q", 64)

    assert %{"secret_key_base" => "[REDACTED]", "ch_url" => "http://ket:[REDACTED]@ch:8123/ket"} =
             Jason.decode!(body)

    assert {403, _} = get.({10, 0, 0, 5})
  end

  test "unknown paths are 404" do
    assert :get |> conn("/nope") |> Admin.call(Admin.init([])) |> Map.fetch!(:status) == 404
  end
end
