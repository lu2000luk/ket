defmodule Mix.Tasks.Ket.Ch.MigrateTest do
  use ExUnit.Case, async: true

  alias Mix.Tasks.Ket.Ch.Migrate

  test "conn_opts parses user, password, host and database path" do
    env = %{"KET_CH_URL" => "http://ket:p%40ss%3Aw@ch:8123/mydb", "KET_CH_CLUSTER" => "c1"}
    assert {opts, "mydb", "c1"} = Migrate.conn_opts(env)

    assert {opts[:username], opts[:password], opts[:hostname], opts[:port]} ==
             {"ket", "p@ss:w", "ch", 8123}
  end

  test "conn_opts tolerates a missing password, userinfo and path" do
    assert {opts, nil, nil} = Migrate.conn_opts(%{"KET_CH_URL" => "http://ket@ch:8123"})
    assert {opts[:username], opts[:password]} == {"ket", ""}
    assert {opts, nil, nil} = Migrate.conn_opts(%{"KET_CH_URL" => "http://ch:8123/"})
    assert {opts[:username], opts[:password]} == {"", ""}
  end

  test "KET_CH_USER and KET_CH_PASSWORD override the URL userinfo, as in the server" do
    env = %{
      "KET_CH_URL" => "http://old:oldpw@ch:8123/d",
      "KET_CH_USER" => "u",
      "KET_CH_PASSWORD" => "p@ss/w"
    }

    assert {opts, "d", nil} = Migrate.conn_opts(env)
    assert {opts[:username], opts[:password]} == {"u", "p@ss/w"}

    assert {opts, nil, nil} =
             Migrate.conn_opts(%{"KET_CH_USER" => "u", "KET_CH_PASSWORD" => "pw"})

    assert {opts[:username], opts[:password], opts[:hostname]} == {"u", "pw", "127.0.0.1"}
  end
end
