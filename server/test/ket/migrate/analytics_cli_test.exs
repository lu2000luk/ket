defmodule Ket.Migrate.AnalyticsCLITest do
  # `ket migrate` analytics preconditions without a database (review fixes of #200): the same-database identity,
  # the password encoding the ClickHouse driver decodes, and the stopped-or-frozen check against stub app-DB repos.
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias Ket.Analytics.Migrate
  alias Ket.Migrate.Analytics

  defmodule NoHeartbeats do
    @moduledoc false
    def __adapter__, do: Ecto.Adapters.Postgres
    def one(_query), do: nil
    def query(_sql, _params), do: {:error, %RuntimeError{message: "no such table"}}
  end

  defmodule Beating do
    @moduledoc false
    def __adapter__, do: Ecto.Adapters.Postgres
    def one(_query), do: nil
    def query(_sql, _params), do: {:ok, %{rows: [[1]]}}
  end

  defmodule Stopped do
    @moduledoc false
    def __adapter__, do: Ecto.Adapters.Postgres
    def one(_query), do: nil
    def query(_sql, _params), do: {:ok, %{rows: [[0]]}}
  end

  defmodule Frozen do
    @moduledoc false
    def __adapter__, do: Ecto.Adapters.Postgres
    def one(_query), do: %{by: "cli", at: 1_790_000_000_000}
    def query(_sql, _params), do: raise("not asked")
  end

  @io [tty: false, color: false]

  defp check(repo, flags) do
    me = self()

    err =
      capture_io(:stderr, fn ->
        out = capture_io(fn -> send(me, {:r, Analytics.running_or_frozen(repo, flags, @io)}) end)
        send(me, {:out, out})
      end)

    assert_received {:r, result}
    assert_received {:out, out}
    {result, out <> err}
  end

  test "the same database is recognized however its URL is spelled" do
    ch = fn url -> [analytics_db: :clickhouse, ch_url: url] end

    assert Migrate.identity(ch.("http://a:b@LOCALHOST/ket")) ==
             Migrate.identity(ch.("http://other@127.0.0.1:80/ket/"))

    assert Migrate.identity(ch.("http://h:8123/ket")) !=
             Migrate.identity(ch.("http://h:8123/ket2"))

    assert Migrate.identity(ch.("http://h:8123/ket")) !=
             Migrate.identity(ch.("http://h:8124/ket"))

    duck = fn p -> [analytics_db: :duckdb, duckdb_path: p] end

    assert Migrate.identity(duck.("/data/./a.duckdb")) ==
             Migrate.identity(duck.("/data/a.duckdb"))

    doris = fn url -> [analytics_db: :doris, doris_url: url] end

    assert Migrate.identity(doris.("mysql://fe/ket")) ==
             Migrate.identity(doris.("mysql://u@FE:9030/ket"))
  end

  test "a password file's value reaches the ClickHouse driver unchanged" do
    pw = "a b+c%d:e@f/g"

    boot =
      Analytics.with_password([analytics_db: :clickhouse, ch_url: "http://ket@h:8123/ket"], pw)

    assert Ket.CH.conn_opts(boot[:ch_url])[:password] == pw
    assert Ket.CH.conn_opts(boot[:ch_url])[:username] == "ket"
  end

  test "a pair that cannot carry the rollups' history needs --accept-rollup-loss" do
    for {from, to} <- [clickhouse: :clickhouse, clickhouse: :duckdb, duckdb: :duckdb] do
      assert Analytics.rollup_loss(from, to, [], @io) == :ok
    end

    err =
      capture_io(:stderr, fn ->
        assert Analytics.rollup_loss(:duckdb, :clickhouse, [], @io) == 2
      end)

    assert err =~ "--accept-rollup-loss"
    assert err =~ "not migrated"

    for {from, to} <- [clickhouse: :doris, doris: :duckdb, duckdb: :doris] do
      capture_io(:stderr, fn -> assert Analytics.rollup_loss(from, to, [], @io) == 2 end)

      capture_io(fn ->
        capture_io(:stderr, fn ->
          assert Analytics.rollup_loss(from, to, [accept_rollup_loss: true], @io) == :ok
        end)
      end)
    end
  end

  # review fix (#200): the lossy-pair refusal comes before either side is opened or the target migrated
  @tag :tmp_dir
  test "a refused lossy pair touches neither side", %{tmp_dir: dir} do
    path = Path.join(dir, "src.duckdb")

    argv =
      ~w(migrate duckdb clickhouse --from-url #{path} --to-url http://ket:ket@127.0.0.1:1/x --yes)

    err =
      capture_io(:stderr, fn ->
        capture_io(fn -> assert Ket.CLI.run(argv, @io ++ [boot: []]) == 2 end)
      end)

    assert err =~ "--accept-rollup-loss"
    refute File.exists?(path)
  end

  test "an unknown heartbeat state without a freeze needs --yes; a beating node refuses; frozen passes" do
    {code, err} = check(NoHeartbeats, [])
    assert code == 2
    assert err =~ "cannot tell whether a Ket node is running"
    assert err =~ "--yes"

    assert {:ok, _} = check(NoHeartbeats, yes: true)
    assert {1, err} = check(Beating, yes: true)
    assert err =~ "a Ket node is running"
    assert {:ok, _} = check(Stopped, [])
    assert {:ok, _} = check(Frozen, [])
  end
end
