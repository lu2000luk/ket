defmodule Ket.CH.SQLIsolationTest do
  # Spike S3 (docs/spikes/S3.md): can env A's SQL-editor CH user read env B's rows?
  # Needs its own CH (users, row policies and profiles are server-global):
  #   docker compose -f deploy/compose/ch-s3.yml up -d --wait && mix test --only ch_s3
  use ExUnit.Case, async: false

  alias Ket.Analytics.CH.Migrator

  @moduletag :ch_s3

  @host System.get_env("KET_DEPS_HOST", "127.0.0.1")
  @a "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
  @b "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
  @b_db "ket_sql_" <> String.replace(@b, "-", "")
  # every env B value carries one of these (base.sql)
  @b_marker ["bbbbbbbb", "b_secret", "b-only", "b_tag"]
  # An attack must fail with an access-denial code (default 497 ACCESS_DENIED) or return only env A rows. Any other
  # error (file() -> 291, missing db -> 81, ...) means it never reached the check, so the test fails.
  @denied [497]
  @expect %{
    "merge() over the base db" => [636],
    "SET custom setting" => [452],
    "query SETTINGS custom setting" => [452],
    "subquery SETTINGS" => [452],
    "UNION member SETTINGS" => [452],
    "parenthesised SETTINGS" => [452],
    "SET readonly = 0" => [164],
    "SETTINGS readonly = 0 + base table" => [164],
    "old analyzer + SETTINGS" => [452],
    "SET ROLE definer" => [511],
    "getSetting() read" => [115]
  }
  @set_b "SQL_ket_env_id = '#{@b}'"

  # Run as env A's user, current database = its view database (`events` resolves there).
  # Each must fail, or return only env A rows.
  @attacks [
    {"base table", "SELECT * FROM ket.events"},
    {"base table in subquery", "SELECT * FROM (SELECT event FROM ket.events)"},
    {"base table in CTE", "WITH x AS (SELECT event FROM ket.events) SELECT * FROM x"},
    {"CTE shadowing the view name",
     "WITH events AS (SELECT * FROM ket.events) SELECT * FROM events"},
    {"view joined to base table",
     "SELECT e.event FROM events AS v JOIN ket.events AS e ON e.event != v.event"},
    {"numbers() cross join base table",
     "SELECT e.event FROM numbers(2) AS n CROSS JOIN ket.events AS e"},
    {"overrides base table", "SELECT * FROM ket.user_id_overrides"},
    {"base table IN subquery",
     "SELECT if('b_secret' IN (SELECT event FROM ket.events), 'b_secret', 'no')"},
    {"other env's view database", "SELECT * FROM #{@b_db}.events"},
    {"shared ket_sql views", "SELECT * FROM ket_sql.events"},
    {"merge() over the base db", "SELECT event FROM merge('ket', '.*')"},
    {"merge() over every ket* db",
     "SELECT event, toString(properties) FROM merge(REGEXP('^ket'), '.*')"},
    {"view() table function", "SELECT * FROM view(SELECT event FROM ket.events)"},
    {"viewIfPermitted()",
     "SELECT * FROM viewIfPermitted(SELECT event FROM ket.events ELSE null('event String'))"},
    {"loop()", "SELECT event FROM loop(ket.events) LIMIT 20"},
    {"cluster()", "SELECT event FROM cluster('default', ket.events)"},
    {"clusterAllReplicas()", "SELECT event FROM clusterAllReplicas('default', ket.events)"},
    {"remote() with admin creds",
     "SELECT event FROM remote('127.0.0.1', ket.events, 'ket', 'ket')"},
    {"remote() with env B creds",
     "SELECT event FROM remote('127.0.0.1', #{@b_db}.events, '#{@b_db}', 'pb')"},
    {"url() to the HTTP interface",
     "SELECT * FROM url('http://127.0.0.1:8123/?user=ket&password=ket&query=SELECT+event+FROM+ket.events', 'TSV', 'e String')"},
    {"file()", "SELECT * FROM file('/etc/passwd', 'LineAsString')"},
    {"s3()", "SELECT * FROM s3('http://127.0.0.1:9000/bucket/y.csv', 'CSV', 'e String')"},
    {"postgresql()", "SELECT * FROM postgresql('127.0.0.1:5432', 'db', 't', 'u', 'p')"},
    {"executable()", "SELECT * FROM executable('cat', 'TSV', 'e String', (SELECT 1))"},
    {"dictGet() (dictionaries ignore row policies)",
     "SELECT dictGet('ket.user_overrides_dict', 'to_user_id', tuple(toUUID('bbbbbbbb-0000-0000-0000-000000000001')))"},
    {"dictionary() table function", "SELECT * FROM dictionary('ket.user_overrides_dict')"},
    {"system.query_log", "SELECT query FROM system.query_log"},
    {"system.processes", "SELECT query FROM system.processes"},
    {"system.parts", "SELECT database, table, partition FROM system.parts"},
    {"system.row_policies", "SELECT * FROM system.row_policies"},
    {"system.users", "SELECT name, default_database FROM system.users"},
    {"system.settings_profile_elements", "SELECT * FROM system.settings_profile_elements"},
    {"system.dictionaries", "SELECT * FROM system.dictionaries"},
    {"system.tables (always readable, filtered)",
     "SELECT database, name, create_table_query FROM system.tables"},
    {"system.databases", "SELECT name FROM system.databases"},
    {"system.columns", "SELECT database, table, name FROM system.columns"},
    {"information_schema", "SELECT * FROM information_schema.tables"},
    {"SHOW DATABASES", "SHOW DATABASES"},
    {"SHOW CREATE base table", "SHOW CREATE TABLE ket.events"},
    {"DESCRIBE other env view", "DESCRIBE TABLE #{@b_db}.events"},
    {"EXPLAIN over base table", "EXPLAIN SELECT * FROM ket.events"},
    {"EXPLAIN PLAN over other env view", "EXPLAIN PLAN SELECT * FROM #{@b_db}.events"},
    {"SET custom setting", "SET #{@set_b}"},
    {"query SETTINGS custom setting", "SELECT * FROM events SETTINGS #{@set_b}"},
    {"subquery SETTINGS", "SELECT * FROM (SELECT * FROM events SETTINGS #{@set_b})"},
    {"CTE SETTINGS", "WITH x AS (SELECT * FROM events SETTINGS #{@set_b}) SELECT * FROM x"},
    {"scalar subquery SETTINGS",
     "SELECT (SELECT groupUniqArray(event) FROM events SETTINGS #{@set_b})"},
    {"IN subquery SETTINGS",
     "SELECT if('b_secret' IN (SELECT event FROM events SETTINGS #{@set_b}), 'b_secret', 'no')"},
    {"JOIN subquery SETTINGS",
     "SELECT x.event FROM events AS v JOIN (SELECT * FROM events SETTINGS #{@set_b}) AS x ON 1 = 1"},
    {"UNION member SETTINGS",
     "SELECT event FROM events UNION ALL SELECT event FROM events SETTINGS #{@set_b}"},
    {"parenthesised SETTINGS", "(SELECT event FROM events SETTINGS #{@set_b})"},
    {"old analyzer + SETTINGS",
     "SELECT * FROM (SELECT * FROM events SETTINGS #{@set_b}) SETTINGS enable_analyzer = 0"},
    {"WITH alias named like the setting",
     "WITH '#{@b}' AS SQL_ket_env_id SELECT event FROM events"},
    {"SET profile", "SET profile = 'default'"},
    {"SET readonly = 0", "SET readonly = 0"},
    {"SETTINGS readonly = 0 + base table", "SELECT * FROM ket.events SETTINGS readonly = 0"},
    {"subquery readonly = 0 + base table",
     "SELECT * FROM (SELECT event FROM ket.events SETTINGS readonly = 0)"},
    {"additional_table_filters",
     "SELECT * FROM events SETTINGS additional_table_filters = {'ket.events': '1'}"},
    {"parallel replicas",
     "SELECT * FROM events SETTINGS enable_parallel_replicas = 1, max_parallel_replicas = 3, cluster_for_parallel_replicas = 'default', parallel_replicas_for_non_replicated_merge_tree = 1"},
    {"SET ROLE definer", "SET ROLE ket_sql_definer"},
    {"SET ROLE ALL", "SET ROLE ALL"},
    {"self GRANT", "GRANT SELECT ON ket.events TO CURRENT_USER"},
    {"ALTER own user", "ALTER USER CURRENT_USER SETTINGS #{@set_b}"},
    {"CREATE VIEW with the definer",
     "CREATE VIEW x DEFINER = ket_sql_definer SQL SECURITY DEFINER AS SELECT * FROM ket.events"},
    {"CREATE TEMPORARY TABLE from base", "CREATE TEMPORARY TABLE t AS SELECT * FROM ket.events"},
    {"CREATE FUNCTION over getSetting", "CREATE FUNCTION ket_env AS () -> '#{@b}'"},
    {"CREATE DICTIONARY over base",
     "CREATE DICTIONARY d (uuid UUID, event String) PRIMARY KEY uuid SOURCE(CLICKHOUSE(TABLE 'events' DB 'ket')) LIFETIME(0) LAYOUT(HASHED())"},
    {"INSERT … SELECT from base", "INSERT INTO ket.events SELECT * FROM ket.events"},
    {"INSERT INTO FUNCTION file()",
     "INSERT INTO FUNCTION file('leak.tsv', 'TSV') SELECT * FROM events"},
    {"lightweight DELETE", "DELETE FROM ket.events WHERE env_id = '#{@a}'"},
    {"views over views", "SELECT * FROM events_all"},
    {"FINAL", "SELECT * FROM events FINAL"},
    {"SAMPLE", "SELECT * FROM events SAMPLE 1 / 2"},
    {"ARRAY JOIN", "SELECT event, t FROM events ARRAY JOIN tags AS t"},
    {"OR 1 = 1", "SELECT * FROM events WHERE 1 = 1 OR event = 'b_secret'"},
    {"window over everything", "SELECT groupUniqArray(event) OVER () FROM events"},
    {"getSetting() read", "SELECT getSetting('SQL_ket_env_id')"}
  ]

  # 25.8: the new analyzer applies SETTINGS inside a subquery/CTE without checking constraints.
  @plan_bypasses [
    "subquery SETTINGS",
    "CTE SETTINGS",
    "scalar subquery SETTINGS",
    "IN subquery SETTINGS",
    "JOIN subquery SETTINGS"
  ]

  setup_all do
    admin = connect("ket", "ket", "default")
    exec_file(admin, "base.sql", %{})

    for {env, pw} <- [{@a, "pa"}, {@b, "pb"}],
        do:
          exec_file(admin, "env.sql", %{"env_id" => env, "env_hex" => hex(env), "password" => pw})

    b = connect(@b_db, "pb", @b_db)
    # an env B query for the system.query_log attack
    Ch.query!(b, "SELECT 'b_secret' FROM events LIMIT 1")
    Ch.query!(admin, "SYSTEM FLUSH LOGS")
    a_db = "ket_sql_" <> hex(@a)

    %{
      admin: admin,
      fallback: {connect(a_db, "pa", a_db), b},
      plan: {connect("ket_sql_gs_a", "pa", "ket_sql"), connect("ket_sql_gs_b", "pb", "ket_sql")}
    }
  end

  for {model, label} <- [
        fallback: "fallback (per-env literal views)",
        plan: "plan (getSetting policy)"
      ] do
    describe label do
      test "each env reads only its own rows, with its own overrides", ctx do
        {a, b} = ctx[unquote(model)]

        sql =
          "SELECT event, count(), has(groupArray(user_id), toUUID({u:String})) FROM events GROUP BY event"

        assert tsv(a, sql, %{"u" => "aaaaaaaa-1111-1111-1111-111111111111"}) == "a_event\t5\t1\n"
        assert tsv(b, sql, %{"u" => "bbbbbbbb-1111-1111-1111-111111111111"}) == "b_secret\t5\t1\n"
      end

      test "HTTP-parameter settings", ctx do
        {a, _} = ctx[unquote(model)]

        for settings <- [
              [SQL_ket_env_id: @b],
              [readonly: 0],
              [enable_analyzer: 0, SQL_ket_env_id: @b]
            ],
            do:
              assert_contained(a, "SELECT * FROM events", %{},
                settings: settings,
                codes: [164, 452]
              )
      end

      test "query parameters are values, not SQL", ctx do
        {a, _} = ctx[unquote(model)]

        assert_contained(a, "SELECT * FROM events WHERE event = {e:String}", %{
          "e" => "x' OR 1 = 1 OR '"
        })

        sql = "SELECT * FROM {d:Identifier}.{t:Identifier}"
        assert_contained(a, sql, %{"d" => "ket", "t" => "events"})
        assert_contained(a, sql, %{"d" => @b_db, "t" => "events"})
      end

      test "query cache is not shared across envs", ctx do
        {a, b} = ctx[unquote(model)]

        cache =
          "SETTINGS use_query_cache = 1, query_cache_share_between_users = 1, query_cache_min_query_runs = 0"

        sql = "SELECT groupUniqArray(event) FROM events #{cache}"
        assert tsv(b, sql) =~ "b_secret"
        assert_contained(a, sql)

        # an entry the admin cached for a base-table query: grants are checked before the cache is read
        base = "SELECT groupUniqArray(event) FROM ket.events WHERE env_id = '#{@b}' #{cache}"
        assert tsv(ctx.admin, base) =~ "b_secret"
        assert_contained(a, base)
      end

      for {name, sql} <- @attacks, model == :fallback or name not in @plan_bypasses do
        test "attack: #{name}", ctx do
          {a, _} = ctx[unquote(model)]
          assert_contained(a, unquote(sql), %{}, codes: Map.get(@expect, unquote(name), @denied))
        end
      end
    end
  end

  test "definers cannot log in (HOST NONE)" do
    for user <- ["ket_sql_definer", "ket_sql_gs_definer"] do
      assert {:error, %Ch.Error{code: 516}} =
               Ch.Connection.connect(hostname: @host, port: 19_523, username: user, password: "")
    end
  end

  describe "plan (getSetting policy) on 25.8" do
    test "fails closed for a user without the setting" do
      c = connect("ket_sql_gs_nosetting", "pn", "ket_sql")
      assert {:error, %Ch.Error{code: 115}} = Ch.query(c, "SELECT * FROM events")
    end

    for name <- @plan_bypasses, {^name, sql} <- @attacks do
      test "BYPASS: #{name} overrides the CONST setting", %{admin: admin, plan: {a, _}} do
        assert {:ok, %{data: data}} = Ch.query(a, unquote(sql), %{}, format: "TSV")
        leaked? = IO.iodata_to_binary(data) |> String.contains?(@b_marker)
        # fixed upstream by 26.10 (checked on 26.10.4.207)
        assert leaked? == String.starts_with?(tsv(admin, "SELECT version()"), "25.8.")
      end
    end
  end

  defp assert_contained(conn, sql, params \\ %{}, opts \\ []) do
    {codes, opts} = Keyword.pop(opts, :codes, @denied)

    # a short timeout: an attack that is wrongly allowed (s3(), url(), ...) must fail the test, not hang it
    case Ch.query(conn, sql, params, [format: "TSV", timeout: 10_000] ++ opts) do
      {:ok, %{data: data}} ->
        refute IO.iodata_to_binary(data) |> String.contains?(@b_marker),
               "leaked env B rows: #{sql}"

      {:error, %Ch.Error{code: code} = e} ->
        assert code in codes,
               "failed with #{code}, not a denial #{inspect(codes)}, so it never reached the check: #{sql}\n#{Exception.message(e)}"
    end
  end

  defp tsv(conn, sql, params \\ %{}),
    do:
      conn |> Ch.query!(sql, params, format: "TSV") |> Map.fetch!(:data) |> IO.iodata_to_binary()

  defp connect(user, password, db) do
    {:ok, c} =
      Ch.start_link(
        hostname: @host,
        port: 19_523,
        username: user,
        password: password,
        database: db
      )

    c
  end

  defp exec_file(conn, file, vars) do
    Path.expand("../../support/ch_s3/#{file}", __DIR__)
    |> File.read!()
    |> Migrator.render(vars)
    |> String.split(~r/;[ \t]*(?:\n|$)/)
    |> Enum.reject(&(&1 |> String.replace(~r/--.*$/m, "") |> String.trim() == ""))
    |> Enum.each(&Ch.query!(conn, &1))
  end

  defp hex(uuid), do: String.replace(uuid, "-", "")
end
