defmodule Mix.Tasks.Ket.Ch.MigrateTest do
  use ExUnit.Case, async: true

  alias Mix.Tasks.Ket.Ch.Migrate

  test "conn_opts parses user, password, host and database path" do
    assert {opts, "mydb"} = Migrate.conn_opts("http://ket:p%40ss%3Aw@ch:8123/mydb")

    assert {opts[:username], opts[:password], opts[:hostname], opts[:port]} ==
             {"ket", "p@ss:w", "ch", 8123}
  end

  test "conn_opts tolerates a missing password, userinfo and path" do
    assert {opts, nil} = Migrate.conn_opts("http://ket@ch:8123")
    assert {opts[:username], opts[:password]} == {"ket", ""}
    assert {opts, nil} = Migrate.conn_opts("http://ch:8123/")
    assert {opts[:username], opts[:password]} == {"default", ""}
  end
end
