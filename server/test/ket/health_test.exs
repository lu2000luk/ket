defmodule Ket.HealthTest do
  use ExUnit.Case, async: true
  import Plug.Test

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

  test "default checks pass in the test app (roles up, migrations done)" do
    assert {true, _} = Ket.Health.ready()
  end

  test "unknown paths are 404" do
    assert :get |> conn("/nope") |> Admin.call(Admin.init([])) |> Map.fetch!(:status) == 404
  end
end
