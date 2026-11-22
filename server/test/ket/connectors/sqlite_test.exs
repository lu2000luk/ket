defmodule Ket.Connectors.SQLiteTest do
  # The sqlite connector (03 §12.2): a local file (behind KET_CONNECTORS_ALLOW_LOCAL_FILES) with PRAGMA query_only
  # reads, and Turso over HTTP against a local Bandit server speaking the Hrana v2 pipeline (backed by its own
  # SQLite file, so results are real SQLite results).
  use Ket.RepoCase, async: false

  alias Ket.{Connectors, Ops}
  alias Ket.Test.ConnectorsFixture

  defmodule Turso do
    @moduledoc false
    # POST /v2/pipeline with "authorization: Bearer tok": runs each execute on the SQLite pool in opts
    import Plug.Conn

    def init(opts), do: opts

    def call(%{method: "POST", path_info: ["v2", "pipeline"]} = conn, db) do
      {:ok, body, conn} = read_body(conn)

      if get_req_header(conn, "authorization") == ["Bearer tok"] do
        results = body |> Jason.decode!() |> Map.fetch!("requests") |> Enum.map(&run(&1, db))
        send_json(conn, 200, %{baton: nil, base_url: nil, results: results})
      else
        send_json(conn, 401, %{error: "unauthorized"})
      end
    end

    def call(conn, _db), do: send_resp(conn, 404, "")

    defp send_json(conn, status, body),
      do:
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(status, Jason.encode!(body))

    defp run(%{"type" => "close"}, _db), do: %{type: "ok", response: %{type: "close"}}

    defp run(%{"type" => "execute", "stmt" => stmt}, db) do
      args = Enum.map(stmt["args"] || [], &arg/1)

      case DBConnection.execute(db, %EctoLibSql.Query{statement: stmt["sql"]}, args) do
        {:ok, _q, r} ->
          %{
            type: "ok",
            response: %{
              type: "execute",
              result: %{
                cols: Enum.map(r.columns || [], &%{name: &1, decltype: nil}),
                rows: Enum.map(r.rows || [], fn row -> Enum.map(row, &value/1) end),
                affected_row_count: r.num_rows || 0,
                last_insert_rowid: nil
              }
            }
          }

        {:error, e} ->
          %{type: "error", error: %{message: Exception.message(e), code: "SQLITE_ERROR"}}
      end
    end

    defp arg(%{"type" => "null"}), do: nil
    defp arg(%{"type" => "integer", "value" => v}), do: String.to_integer(v)
    defp arg(%{"type" => "float", "value" => v}), do: v
    defp arg(%{"type" => "text", "value" => v}), do: v
    defp arg(%{"type" => "blob", "base64" => b}), do: Base.decode64!(b, padding: false)

    defp value(nil), do: %{type: "null"}
    defp value(n) when is_integer(n), do: %{type: "integer", value: Integer.to_string(n)}
    defp value(f) when is_float(f), do: %{type: "float", value: f}

    defp value(b) when is_binary(b),
      do:
        if(String.valid?(b),
          do: %{type: "text", value: b},
          else: %{type: "blob", base64: Base.encode64(b, padding: false)}
        )
  end

  setup do
    c = ConnectorsFixture.tenancy()
    on_exit(ConnectorsFixture.allow_hosts(allow_local_files: true))

    path =
      Path.join(
        System.tmp_dir!(),
        "ket_cnn_#{Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)}.db"
      )

    {:ok, db} = DBConnection.start_link(EctoLibSql, database: path, pool_size: 1)

    for sql <- [
          "CREATE TABLE accounts (id INTEGER PRIMARY KEY, plan TEXT, amount REAL, blob BLOB)",
          """
          WITH RECURSIVE s(v) AS (SELECT 1 UNION ALL SELECT v + 1 FROM s WHERE v < 30)
          INSERT INTO accounts (id, plan, amount, blob)
          SELECT v, CASE WHEN v % 2 = 0 THEN 'pro' ELSE 'free' END, 12.5, x'ff00' FROM s
          """
        ],
        do: {:ok, _, _} = DBConnection.execute(db, %EctoLibSql.Query{statement: sql}, [])

    on_exit(fn ->
      File.rm(path)
      File.rm(path <> "-wal")
      File.rm(path <> "-shm")
    end)

    {:ok, _} =
      Ops.run("connectors.create", c.admin, %{project_id: c.project, name: "lite", kind: "sqlite"})

    Map.merge(c, %{path: path, db: db})
  end

  defp configure(c, params),
    do: Ops.run("connectors.configure", c.admin, Map.merge(%{env_id: c.env, id: "lite"}, params))

  defp sql(c, sql, params \\ [], opts \\ []),
    do:
      Connectors.query(
        %{org_id: c.org, project_id: c.project, env_id: c.env},
        "lite",
        "sql.query",
        %{"sql" => sql, "params" => params},
        opts
      )

  describe "a local file" do
    test "rows, caps and query_only reads", c do
      assert {:ok, %{settings: %{"path" => path}}} = configure(c, %{url: "file:" <> c.path})
      assert path == c.path

      assert {:ok, %{columns: ~w(id plan amount blob), rows: [row], rowCount: 1}} =
               sql(c, "SELECT * FROM accounts WHERE id = ?", [2])

      assert row == %{
               "id" => 2,
               "plan" => "pro",
               "amount" => 12.5,
               "blob" => %{"$base64" => "/wA="}
             }

      assert {:ok, %{rowCount: 5, truncated: true}} =
               sql(c, "SELECT id FROM accounts", [], max_rows: 5)

      # SQLite stops at max_rows + 1, so an endless recursive CTE returns (the NIF would collect it forever)
      assert {:ok, %{rows: [%{"x" => 1} | _], rowCount: 5, truncated: true}} =
               sql(
                 c,
                 "WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM n) SELECT x FROM n;",
                 [],
                 max_rows: 5
               )

      # read access refuses writes in the session itself (not only by prefix)
      assert {:error, %{code: :forbidden}} = sql(c, "UPDATE accounts SET plan = 'x'")
      assert {:error, %{code: :forbidden}} = sql(c, "WITH x AS (SELECT 1) DELETE FROM accounts")

      {:ok, _} = configure(c, %{mode: "read_write"})
      assert {:error, %{code: :forbidden}} = sql(c, "UPDATE accounts SET plan = 'x'")

      assert {:ok, %{command: "update", rowCount: 15}} =
               sql(c, "UPDATE accounts SET plan = ? WHERE plan = ?", ["team", "pro"],
                 access: :write
               )

      assert {:ok, %{rows: [%{"n" => 15}]}} =
               sql(c, "SELECT count(*) AS n FROM accounts WHERE plan = ?", ["team"])

      assert {:ok, %{ok: true}} =
               Ops.run("connectors.test", c.admin, %{env_id: c.env, id: "lite"})
    end

    test "needs KET_CONNECTORS_ALLOW_LOCAL_FILES and an existing absolute path", c do
      assert {:error, %{code: :invalid_input, message: "settings.path must be" <> _}} =
               configure(c, %{settings: %{"path" => "relative.db"}})

      assert {:ok, _} = configure(c, %{settings: %{"path" => c.path <> ".missing"}})

      assert {:error, %{code: :connector_error, details: %{reason: "connect"}}} =
               sql(c, "SELECT 1")

      Application.put_env(:ket, Ket.Connectors, allow_hosts: ["127.0.0.1"])

      assert {:error, %{code: :invalid_input, message: "local SQLite files need" <> _}} =
               configure(c, %{settings: %{"path" => c.path}})
    end
  end

  describe "Turso over HTTP" do
    setup c do
      bandit =
        start_supervised!(
          {Bandit, plug: {Turso, c.db}, port: 0, ip: :loopback, startup_log: false}
        )

      {:ok, {_, port}} = ThousandIsland.listener_info(bandit)
      Map.put(c, :url, "http://127.0.0.1:#{port}")
    end

    test "the Hrana pipeline: args, values, read checks, writes", c do
      assert {:ok, %{settings: %{"url" => url}, has_credentials: true}} =
               configure(c, %{url: c.url <> "?authToken=tok"})

      assert url == c.url

      assert {:ok, %{rows: [row], columns: ~w(id plan amount blob)}} =
               sql(c, "SELECT * FROM accounts WHERE id = ? AND plan = ?", [2, "pro"])

      assert row == %{
               "id" => 2,
               "plan" => "pro",
               "amount" => 12.5,
               "blob" => %{"$base64" => "/wA="}
             }

      assert {:ok, %{rows: rows, truncated: true}} =
               sql(c, "SELECT id FROM accounts", [], max_rows: 3)

      assert Enum.map(rows, & &1["id"]) == [1, 2, 3]

      # blobs go out as Hrana blobs
      assert {:ok, %{rows: [%{"n" => 15}]}} =
               sql(c, "SELECT count(*) AS n FROM accounts WHERE blob = ? AND plan = ?", [
                 %{"$base64" => "/wA="},
                 "pro"
               ])

      # read access: one read statement (best effort)
      assert {:error, %{code: :forbidden}} = sql(c, "DELETE FROM accounts")
      assert {:error, %{code: :forbidden}} = sql(c, "SELECT 1; DELETE FROM accounts")
      assert {:ok, _} = sql(c, "SELECT 'a;b' AS s; ")
      assert {:error, %{code: :forbidden}} = sql(c, "WITH x AS (SELECT 1) DELETE FROM accounts")

      {:ok, _} = configure(c, %{mode: "read_write"})

      assert {:ok, %{command: "delete", rowCount: 1}} =
               sql(c, "DELETE FROM accounts WHERE id = ?", [1], access: :write)

      assert {:error, %{code: :connector_error, message: msg}} = sql(c, "SELECT * FROM nope")
      assert msg =~ "nope"

      assert {:ok, %{ok: true}} =
               Ops.run("connectors.test", c.admin, %{env_id: c.env, id: "lite"})

      {:ok, _} = configure(c, %{credentials: %{"auth_token" => "bad-TOKEN-5"}})

      assert {:error, %{code: :connector_error, details: %{status: 401}, message: m}} =
               sql(c, "SELECT 1")

      refute m =~ "bad-TOKEN-5"
    end
  end
end
