defmodule Ket.AnalyticsTest do
  # The seam (11 §3): backend selection, KET_ANALYTICS_DB, error kinds, and the ClickHouse backend's calls against the
  # dev-deps ClickHouse (a throwaway database).
  use ExUnit.Case, async: true

  alias Ket.Analytics
  alias Ket.Analytics.{Capabilities, Error, Result}
  alias Ket.Analytics.CH
  alias Ket.Analytics.Dialect.CH, as: D
  alias Ket.Query.Executor

  @host System.get_env("KET_DEPS_HOST", "127.0.0.1")

  describe "selection and config" do
    test "clickhouse is the default backend, with its dialect and capabilities" do
      assert Analytics.backend([]) == CH
      assert Analytics.backend(analytics_db: :clickhouse) == CH
      assert Analytics.dialect() == D

      assert %Capabilities{name: :clickhouse, fold: :native, rollups: :mv} =
               Analytics.capabilities()

      assert Capabilities.to_map(Analytics.capabilities()).insert_dedup == :token
      assert Analytics.database(ch_url: "http://h:8123/kdb") == "kdb"
      assert Analytics.database(ch_url: "http://h:8123/") == "ket"
      refute Analytics.configured?([])
      assert Analytics.configured?(ch_url: "http://h:8123")
    end

    test "KET_ANALYTICS_DB is validated and defaults to clickhouse" do
      assert {:ok, c} = Ket.Config.from_env(%{})
      assert c[:analytics_db] == :clickhouse
      assert {:ok, c} = Ket.Config.from_env(%{"KET_ANALYTICS_DB" => "clickhouse"})
      assert c[:analytics_db] == :clickhouse

      assert {:error, msg} = Ket.Config.from_env(%{"KET_ANALYTICS_DB" => "mongo"})
      assert msg =~ "KET_ANALYTICS_DB: expected clickhouse"
      assert "KET_ANALYTICS_DB" in Ket.Config.env_vars()
      # the names Ket.Config accepts are exactly the backends Ket.Analytics has
      assert Enum.sort(Analytics.names()) == [:clickhouse, :doris, :duckdb]
      # Ket.Config accepts every backend Ket.Analytics has
      assert :clickhouse in Analytics.names()

      for n <- Analytics.names() do
        assert {:ok, c} = Ket.Config.from_env(%{"KET_ANALYTICS_DB" => Atom.to_string(n)})
        assert c[:analytics_db] == n
      end
    end

    test "KET_CH_URL is required in production only with the clickhouse backend" do
      prod = fn env -> Ket.Config.from_env(env, prod?: true) end
      assert {:error, "KET_CH_URL: required" <> _} = prod.(prod_env())

      assert {:error, "KET_CH_URL: required" <> _} =
               prod.(Map.put(prod_env(), "KET_ANALYTICS_DB", "clickhouse"))

      assert {:ok, _} = prod.(Map.put(prod_env(), "KET_CH_URL", "http://ket:ket@ch:8123/ket"))
    end
  end

  describe "errors" do
    test "ClickHouse codes map to neutral kinds" do
      assert CH.kind(159, "") == :timeout
      assert Enum.map([158, 307, 396], &CH.kind(&1, "")) == [:row_limit, :row_limit, :row_limit]
      assert CH.kind(241, "") == :memory
      assert CH.kind(394, "") == :cancelled
      assert CH.kind(427, "") == :bad_regex
      assert CH.kind(6, "") == :rejected
      assert CH.kind(252, "Too many partitions for single INSERT block") == :rejected
      assert CH.kind(252, "Too many parts") == :failed
      assert CH.kind(60, "") == :failed

      e = CH.error(%Ch.Error{code: 241, message: "boom"})
      assert %Error{kind: :memory, code: 241, message: "boom"} = e
      assert Exception.message(e) == "boom"
      assert Executor.map_error(e).code == :query_limit

      assert Executor.map_error(%Error{kind: :failed, code: 60}).details == %{
               ch_code: 60
             }

      assert Ket.Error.ch_unavailable(__MODULE__, e).details == %{ch_code: 241}
    end
  end

  describe "the ClickHouse dialect" do
    test "fragments are the text the compilers wrote before #191" do
      assert D.param("p0", "Array(String)") == "{p0:Array(String)}"
      assert D.final("db.t") == "db.t FINAL"
      assert D.sample("db.events", 0.1) == "db.events SAMPLE 0.1"
      assert D.arg_min("bv", "ts", "c") == "argMinIf(bv, ts, c)"
      assert D.arg_max("v", "version", nil) == "argMax(v, version)"
      assert D.uniq("u", :exact, nil) == "uniqExact(u)"
      assert D.uniq("u", :approx, "c") == "uniqIf(u, c)"
      assert D.merge(:arg_min, "host") == "argMinMerge(host)"
      assert D.array_join("sts", "st") == "ARRAY JOIN sts AS st"
      assert D.time_bucket("day", "ts") == "toStartOfDay(ts, {tz:String})"
      assert D.period_index("year", "ts") == "toInt64(toYear(ts, {tz:String}))"
      assert D.quantiles("x", [0.5, 0.9], nil, :approx) == "quantiles(0.5, 0.9)(x)"
      assert D.window_funnel(60, "ts", ["a", "b"]) == "windowFunnel(60)(ts, a, b)"
      assert D.quote_ident("a`b") == "`a\\`b`"
      assert D.lit("it's") == "'it\\'s'"
      assert D.render("SELECT {p0:UUID}", %{"p0" => 1}) == {"SELECT {p0:UUID}", %{"p0" => 1}}
    end
  end

  describe "against ClickHouse" do
    setup do
      {:ok, admin} =
        Ch.start_link(hostname: @host, port: 18_123, username: "ket", password: "ket")

      db = "ket_an_" <> Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)
      Ch.query!(admin, "CREATE DATABASE #{db}")

      Ch.query!(admin, """
      CREATE TABLE #{db}.t (env_id UUID, n UInt32, s String)
      ENGINE = MergeTree ORDER BY (env_id, n) SETTINGS non_replicated_deduplication_window = 100
      """)

      on_exit(fn ->
        {:ok, c} = Ch.start_link(hostname: @host, port: 18_123, username: "ket", password: "ket")
        Ch.query!(c, "DROP DATABASE IF EXISTS #{db} SYNC")
      end)

      {:ok, conn} =
        Ch.start_link(
          hostname: @host,
          port: 18_123,
          username: "ket",
          password: "ket",
          database: db,
          settings: [async_insert: 0]
        )

      %{conn: conn, db: db}
    end

    test "insert, token dedup, query, update, delete, estimate", %{conn: conn} do
      env = <<1::128>>
      opts = [conn: conn, columns: ~w(env_id n s), types: ["UUID", "UInt32", "String"]]
      rows = [[env, 1, "a"], [env, 2, "b"]]

      assert :ok = Analytics.insert("t", rows, opts ++ [token: "tok-1"])
      # a replay with the same token and rows is dropped
      assert :ok = Analytics.insert("t", rows, opts ++ [token: "tok-1"])

      data = Analytics.encode([[env, 3, "c"]], ["UUID", "UInt32", "String"])
      assert Analytics.row_env(IO.iodata_to_binary(data)) == env
      assert :ok = Analytics.insert_encoded(:t, data, Keyword.delete(opts, :types))

      assert {:ok, %Result{rows: [[3]], num_rows: 1}} =
               Analytics.query({"SELECT count() FROM t", %{}}, conn: conn)

      assert %Result{rows: [["b"]]} =
               Analytics.query!({"SELECT s FROM t WHERE n = {n:UInt32}", %{"n" => 2}}, conn: conn)

      assert :ok = Analytics.update("t", "s = 'z'", {"n = {n:UInt32}", %{"n" => 1}}, conn: conn)
      assert :ok = Analytics.delete("t", {"n = {n:UInt32}", %{"n" => 3}}, conn: conn)

      assert :ok =
               Analytics.insert_select("t", {"SELECT env_id, n + 10, s FROM t", %{}}, conn: conn)

      assert {:ok, %Result{rows: rows}} =
               Analytics.query({"SELECT n, s FROM t ORDER BY n", %{}}, conn: conn)

      assert rows == [[1, "z"], [2, "b"], [11, "z"], [12, "b"]]
      assert {:ok, %{rows: [_ | _]}} = Analytics.estimate({"SELECT * FROM t", %{}}, conn: conn)
      assert :ok = Analytics.purge_physical("t", conn: conn)
    end

    test "errors are neutral, streams return the callback's value, cancel never fails", %{
      conn: conn
    } do
      assert {:error, %Error{kind: :failed, code: 60}} =
               Analytics.query({"SELECT * FROM nope", %{}}, conn: conn)

      assert_raise Error, fn -> Analytics.query!({"SELECT * FROM nope", %{}}, conn: conn) end

      assert {:error, %Error{kind: :rejected}} =
               Analytics.insert_encoded("t", "\x01", conn: conn, columns: ~w(env_id n s))

      assert {:ok, "1\n2\n"} =
               Analytics.stream(
                 {"SELECT number + 1 FROM numbers(2)", %{}},
                 [conn: conn, format: "TSV"],
                 fn chunks -> chunks |> Enum.map(& &1.data) |> IO.iodata_to_binary() end
               )

      assert {:error, %Error{code: 60}} =
               Analytics.stream({"SELECT * FROM nope", %{}}, [conn: conn], &Enum.to_list/1)

      assert :ok = Analytics.cancel("no-such-query", conn: conn)
      assert :ok = Analytics.cancel("no-such-", conn: conn, prefix: true, sync: true)
      assert %{read_rows: 0, fraction: nil} = Analytics.progress("no-such-", conn: conn)
      assert Analytics.ping(conn) == :ok
    end
  end

  defp prod_env,
    do: %{
      "KET_PUBLIC_URL" => "https://ket.example.com",
      "KET_SECRET_KEY_BASE" => String.duplicate("k", 64),
      "KET_APP_DB_URL" => "file:/tmp/app.db"
    }
end
