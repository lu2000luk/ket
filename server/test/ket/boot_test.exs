defmodule Ket.BootTest do
  use ExUnit.Case, async: true

  test "CH url parses into connection options" do
    assert Ket.CH.conn_opts("http://ket:p%40ss@clickhouse:8123/ket") ==
             [
               scheme: "http",
               hostname: "clickhouse",
               port: 8123,
               username: "ket",
               password: "p@ss",
               database: "ket"
             ]

    assert Ket.CH.conn_opts("http://h:1")[:database] == "default"
  end

  test "KET_AUTO_MIGRATE parses" do
    assert {:ok, c} = Ket.Config.from_env(%{"KET_AUTO_MIGRATE" => "false"})
    refute c[:auto_migrate]
    assert {:ok, c} = Ket.Config.from_env(%{})
    assert c[:auto_migrate]

    assert {:error, "KET_AUTO_MIGRATE: expected true or false" <> _} =
             Ket.Config.from_env(%{"KET_AUTO_MIGRATE" => "yes"})
  end

  test "child specs only include configured dependencies, migrate before the CH pools" do
    ids = fn boot -> for s <- Ket.Boot.child_specs(boot), do: Supervisor.child_spec(s, []).id end
    assert ids.(roles: [:api]) == [:migrate]
    assert Ket.Repo in ids.(roles: [:api], app_db_url: "file:/tmp/x.db")

    all = ids.(roles: [:api], app_db_url: "file:/tmp/x.db", ch_url: "http://h:8123/ket")
    assert Enum.find_index(all, &(&1 == :migrate)) < Enum.find_index(all, &(&1 == Ket.CH.Write))
    assert Ket.CH.Write in all
  end
end
