defmodule Ket.Insights.SQLBuilderTest do
  # The visual query builder on the backends (15 §7.2–§7.4, #292): every operator × type, measure, bucket, relation
  # and formula of `Ket.Test.BuilderCases` prints KetQL that runs through `Ket.Insights.SQL.run/2` on ClickHouse and
  # DuckDB with the same rows (Doris: the goldens in test/ket/query/builder_test.exs), plus the `sql.build` and
  # `sql.unbuild` Ops and the `builder` state of saved SQL insights.
  use Ket.AnalyticsCase, repo: true

  alias Ket.{Actor, Error, Ops, Tenancy}
  alias Ket.Analytics.CH.Editor
  alias Ket.Insights.{Saved, SQL}
  alias Ket.Query.Builder
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, ProjectGrant}
  alias Ket.Test.BuilderCases, as: Cases

  @host System.get_env("KET_DEPS_HOST", "127.0.0.1")
  @secret String.duplicate("k", 64)

  setup_all do
    fx = F.setup_db()
    F.events(fx, Cases.events(F.env()))
    F.user_props(fx, [{1, "country", ~s("IT"), "string", 1}])
    F.group_props(fx, [{0, "acme", "name", ~s("Acme"), "string", 1}])

    boot = Application.get_env(:ket, :boot, [])

    Application.put_env(
      :ket,
      :boot,
      Keyword.merge(boot,
        ch_url: "http://ket:ket@#{@host}:18123/#{fx.db}",
        secret_key_base: @secret
      )
    )

    on_exit(fn ->
      Application.put_env(:ket, :boot, boot)
      drop_editor(fx, F.env())
      F.drop(fx)
    end)

    opts = [
      env_id: F.env(),
      database: fx.db,
      secret: @secret,
      conn: fx.r,
      admin_conn: fx.w,
      group_types: %{"company" => 0},
      cohorts: []
    ]

    %{fx: fx, opts: opts}
  end

  # ClickHouse editor users are server-global (named per env UUID); DuckDB has none
  defp drop_editor(%{backend: :clickhouse} = fx, env) do
    {:ok, c} = Ch.start_link(F.conn())
    Editor.drop(env, database: fx.db, conn: c)
  end

  defp drop_editor(_, _), do: :ok

  defp run!(c, state, key) do
    {:ok, q} = Builder.build(state)
    res = SQL.run(%{query: q, variables: Cases.variables()}, c.opts)
    assert {:ok, %{rows: rows} = r} = res, "#{key}: #{q}\n#{inspect(res)}"

    # rows only (column types are per backend); a zoned bucket is local time on ClickHouse, the UTC instant on DuckDB;
    # toString of an unset user property is '' on ClickHouse, NULL on DuckDB
    parity(Enum.map(rows, fn row -> Enum.map(row, &loose/1) end), key)
    r
  end

  defp loose(nil), do: ""

  defp loose(v) when is_binary(v),
    do: if(v =~ ~r/\A\d{4}-\d\d-\d\d[ T]\d\d:\d\d:\d\d/, do: :time, else: v)

  defp loose(v), do: v

  defp norm(v) when is_float(v) and v == trunc(v), do: trunc(v)
  defp norm(v), do: v

  test "every operator × type filters as written", c do
    for {name, cond, n} <- Cases.conditions() do
      %{rows: [[count]]} = run!(c, Cases.count_state(cond), name)
      if n, do: assert(count == n, "#{name}: #{count}, expected #{n}")
    end
  end

  test "summaries, buckets, relations and arrays run", c do
    for {name, state} <- Cases.states(), do: run!(c, state, name)
  end

  test "a summary's measures over the purchases, by plan", c do
    state = %{
      "source" => "events",
      "filters" => %{"all" => [%{"ref" => "events.event", "op" => "eq", "value" => "purchase"}]},
      "summarize" => %{
        "group_by" => [%{"ref" => "events.properties.plan"}],
        "measures" => [
          %{"fn" => "count"},
          %{"fn" => "uniq", "ref" => "events.user_id"},
          %{"fn" => "sum", "ref" => "events.properties.amount"},
          %{"fn" => "max", "ref" => "events.properties.amount"},
          %{"fn" => "median", "ref" => "events.properties.amount"},
          %{
            "fn" => "count_if",
            "where" => %{"ref" => "events.properties.amount", "op" => "gt", "value" => 500}
          }
        ]
      },
      "sort" => [%{"ref" => "plan", "dir" => "asc"}]
    }

    %{rows: rows} = run!(c, state, :summary)

    assert Enum.map(rows, &Enum.map(&1, fn v -> norm(v) end)) == [
             ["free", 1, 1, 300, 300, 300, 0],
             ["pro", 1, 1, 1250, 1250, 1250, 1]
           ]
  end

  test "a bucket in a zone", c do
    state = %{
      "source" => "events",
      "summarize" => %{
        "bucket" => %{"ref" => "events.timestamp", "unit" => "day", "tz" => "America/New_York"},
        "measures" => [%{"fn" => "count"}]
      },
      "sort" => [%{"ref" => "day", "dir" => "asc"}]
    }

    # b5 (03-02 02:00 UTC) is 03-01 in New York
    %{rows: rows} = run!(c, state, :zoned)
    assert Enum.map(rows, &List.last/1) == [3, 2]
  end

  test "users with their aggregated events", c do
    state = %{
      "source" => "users",
      "joins" => [%{"relation" => "users.events", "measures" => [%{"fn" => "count"}]}],
      "columns" => [%{"ref" => "their_events.count"}],
      "sort" => [%{"ref" => "their_events.count", "dir" => "desc"}]
    }

    %{rows: rows} = run!(c, state, :users_events)
    assert Enum.take(List.flatten(rows), 3) == [2, 2, 1]
  end

  test "formula functions compute the same values", c do
    for {f, expected} <- Cases.formulas() do
      %{rows: rows} = run!(c, Cases.formula_state(f), f)
      values = Enum.map(rows, fn [v] -> norm(v) end)
      if expected != :any, do: assert(values == expected, "#{f}: #{inspect(values)}")
    end
  end

  describe "Ops" do
    setup %{fx: fx} do
      {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
      {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

      {:ok, env} =
        Tenancy.create_environment(%{
          project_id: p.id,
          slug: "prod",
          name: "Prod",
          kind: :production
        })

      {:ok, bin} = Ket.ID.decode(env.id, "env")
      {:ok, uuid} = Ecto.UUID.load(bin)
      on_exit(fn -> drop_editor(fx, uuid) end)

      viewer = Repo.insert!(%Member{email: "v@b.c"})
      nobody = Repo.insert!(%Member{email: "n@b.c"})
      Repo.insert!(%ProjectGrant{project_id: p.id, member_id: viewer.id, role: "viewer"})
      actor = fn m -> %Actor{kind: :member, id: m.id, org_id: org.id, request_id: "req-1"} end

      %{
        env: env,
        prj: p,
        viewer: actor.(viewer),
        nobody: actor.(nobody),
        run: [conn: fx.r, admin_conn: fx.w]
      }
    end

    test "registered with sql:read, read risk and their routes" do
      for {name, path} <- [{"sql.build", "/sql/build"}, {"sql.unbuild", "/sql/unbuild"}] do
        assert {:ok, op} = Ops.fetch(name)

        assert {op.permission, op.scope, op.risk, op.http} ==
                 {"sql:read", :environment, :read,
                  {:post, "/api/v1/environments/:env_id" <> path}}
      end
    end

    test "sql.build returns the canonical KetQL, the backend's SQL and the relations", c do
      state = %{
        "source" => "events",
        "filters" => %{"all" => [%{"ref" => "events.event", "op" => "eq", "value" => "purchase"}]},
        "summarize" => %{
          "measures" => [%{"fn" => "count"}],
          "bucket" => %{"ref" => "events.timestamp", "unit" => "day"}
        },
        "limit" => 100
      }

      assert {:ok, out} =
               Ops.run("sql.build", c.viewer, %{"env_id" => c.env.id, "state" => state}, c.run)

      assert out.query ==
               "SELECT toStartOfDay(events.timestamp) AS day, count() AS count\nFROM events\n" <>
                 "WHERE events.event = 'purchase'\nGROUP BY toStartOfDay(events.timestamp)\nLIMIT 100"

      assert out.state == state
      assert out.referenced_views == ["events"]
      assert is_binary(out.sql) and out.sql =~ "purchase"
      assert ["events.user", "events.session", "events.group"] = Enum.map(out.relations, & &1.id)

      assert {:error, %Error{code: :invalid_input, details: %{path: "source"}}} =
               Ops.run(
                 "sql.build",
                 c.viewer,
                 %{"env_id" => c.env.id, "state" => %{"source" => "x"}},
                 c.run
               )

      assert {:error, %Error{code: :forbidden}} =
               Ops.run("sql.build", c.nobody, %{"env_id" => c.env.id, "state" => state}, c.run)
    end

    test "sql.unbuild: a state, positioned reasons, raw dialects", c do
      in_env = &Map.put(&1, "env_id", c.env.id)

      assert {:ok, %{fits: true, reasons: [], state: %{"source" => "events"}}} =
               Ops.run(
                 "sql.unbuild",
                 c.viewer,
                 in_env.(%{
                   "query" => "SELECT event, count() AS count FROM events GROUP BY event"
                 })
               )

      assert {:ok,
              %{
                fits: false,
                state: nil,
                reasons: [%{message: "Uses a window function", line: 1, column: 28, position: 27}]
              }} =
               Ops.run(
                 "sql.unbuild",
                 c.viewer,
                 in_env.(%{"query" => "SELECT event, row_number() OVER () FROM events"})
               )

      assert {:ok,
              %{fits: false, reasons: [%{message: "a raw duckdb query never fits the builder"}]}} =
               Ops.run(
                 "sql.unbuild",
                 c.viewer,
                 in_env.(%{"query" => "SELECT 1", "dialect" => "duckdb"})
               )

      assert {:error, %Error{code: :forbidden}} =
               Ops.run("sql.unbuild", c.nobody, in_env.(%{"query" => "SELECT 1"}))
    end

    test "a saved SQL insight keeps, re-derives or drops its builder state", c do
      state = %{
        "source" => "events",
        "summarize" => %{
          "group_by" => [%{"ref" => "events.event"}],
          "measures" => [%{"fn" => "count"}]
        }
      }

      {:ok, text} = Builder.build(state)
      other = %{"source" => "users", "columns" => [%{"ref" => "users.user_id"}]}

      save = fn q ->
        Saved.create(c.prj.id, %{name: "b", query: Map.put(q, "kind", "sql")}, nil)
      end

      assert {:ok, %{query: %{"builder" => ^state}}} =
               save.(%{"query" => text <> "\n", "builder" => state})

      # the text is authoritative: a stale state is replaced by the text's own
      assert {:ok, %{query: %{"builder" => ^state}}} =
               save.(%{"query" => text, "builder" => other})

      assert {:ok, %{query: q}} =
               save.(%{
                 "query" => "SELECT event FROM events WHERE event LIKE 'a%'",
                 "builder" => other
               })

      refute Map.has_key?(q, "builder")

      assert {:ok, %{query: q}} =
               save.(%{
                 "query" => "SELECT 1",
                 "dialect" => to_string(c.backend),
                 "builder" => other
               })

      refute Map.has_key?(q, "builder")

      assert {:error, %Error{code: :invalid_input}} =
               save.(%{"query" => text, "builder" => %{"source" => "x"}})
    end
  end
end
