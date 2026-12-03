defmodule Ket.Query.KetQLTest.H do
  @moduledoc false
  # the expected join SQL, used by the case table at compile time
  def up(cols, keys),
    do:
      "LEFT JOIN (SELECT `user_id`, #{cols} FROM `db`.`user_properties_latest` WHERE `key` IN (#{keys}) " <>
        "GROUP BY `user_id`) AS `__up` ON `__up`.`user_id` = `events`.`user_id`"

  def col(p, name),
    do: "JSONExtract(anyIf(`value`, `key` = {#{p}:String}), 'Dynamic') AS `#{name}`"
end

defmodule Ket.Query.KetQLTest do
  # KetQL sugar translation and the statement checks (02 §10.7.2, §10.7.3), table-driven. Pure: no ClickHouse here;
  # test/ket/insights/sql_pentest_test.exs runs translations against ClickHouse.
  use ExUnit.Case, async: true

  alias Ket.Error
  alias Ket.Query.KetQL

  import Ket.Query.KetQLTest.H

  @coh Ket.ID.encode("coh", <<1::128>>)
  @usr Ket.ID.encode("usr", <<2::128>>)
  @ses Ket.ID.encode("ses", <<3::128>>)
  @u1 "00000000-0000-0000-0000-000000000001"
  @u2 "00000000-0000-0000-0000-000000000002"
  @u3 "00000000-0000-0000-0000-000000000003"

  # {KetQL, options, ClickHouse SQL, bound params}
  @cases [
    {"promoted property", "SELECT properties.$os FROM events", [],
     "SELECT `events`.`os` FROM events", %{}},
    {"promoted property without $", "SELECT properties.os FROM events", [],
     "SELECT `events`.`os` FROM events", %{}},
    {"nested JSON property, qualified", "SELECT e.properties.plan.tier FROM events AS e", [],
     "SELECT `e`.`properties`.`plan`.`tier` FROM events AS e", %{}},
    {"typed property", "SELECT properties.plan FROM events",
     [prop_types: %{"event" => %{"plan" => "String"}}],
     "SELECT (`events`.`properties`.`plan`::String) FROM events", %{}},
    {"literal dot in a quoted key", "SELECT properties.`a.b` FROM events", [],
     "SELECT `events`.`properties`.`a%2Eb` FROM events", %{}},
    {"promoted $app_namespace", "SELECT properties.$app_namespace FROM events", [],
     "SELECT `events`.`app_namespace` FROM events", %{}},
    {"$channel_type is the channel expression",
     "SELECT properties.$channel_type FROM events AS e", [],
     "SELECT " <>
       Ket.Query.Channels.sql(
         "`e`.`referring_domain`",
         "`e`.`utm_source`",
         "`e`.`utm_medium`",
         Ket.Query.Channels.event_click_sql("`e`.`properties`")
       ) <> " FROM events AS e", %{}},
    {"$ key that is not promoted", "SELECT properties.$ai_model FROM events", [],
     "SELECT `events`.`properties`.`$ai_model` FROM events", %{}},
    {"properties of a subquery are left alone",
     "SELECT properties.x FROM (SELECT 1 AS properties)", [],
     "SELECT properties.x FROM (SELECT 1 AS properties)", %{}},
    {"an alias named properties is left alone",
     "SELECT map('a', 1) AS properties, properties.a FROM events", [],
     "SELECT map('a', 1) AS properties, properties.a FROM events", %{}},
    {"a CTE named user is left alone",
     "WITH user AS (SELECT 1 AS properties) SELECT user.properties.plan FROM user", [],
     "WITH user AS (SELECT 1 AS properties) SELECT user.properties.plan FROM user", %{}},
    {"user property", "SELECT user.properties.plan FROM events", [],
     "SELECT `__up`.`plan` FROM events " <> up(col("p0", "plan"), "{p0:String}"),
     %{"p0" => "plan"}},
    {"person alias, two keys share one join",
     "SELECT person.properties.plan FROM events WHERE user.properties.country = 'IT'", [],
     "SELECT `__up`.`plan` FROM events " <>
       up(col("p0", "plan") <> ", " <> col("p1", "country"), "{p0:String}, {p1:String}") <>
       " WHERE `__up`.`country` = 'IT'", %{"p0" => "plan", "p1" => "country"}},
    {"typed user property", "SELECT user.properties.age FROM events",
     [prop_types: %{"user" => %{"age" => "Float64"}}],
     "SELECT `__up`.`age` FROM events " <>
       up("JSONExtract(anyIf(`value`, `key` = {p0:String}), 'Float64') AS `age`", "{p0:String}"),
     %{"p0" => "age"}},
    {"user store key", "SELECT user.kv.discount FROM events", [],
     "SELECT `__ukv`.`discount` FROM events LEFT JOIN (SELECT `user_id`, " <>
       "JSONExtract(anyIf(`value`, `key` = {p0:String}), 'Dynamic') AS `discount` FROM `db`.`user_kv_latest` " <>
       "WHERE `key` IN ({p0:String}) GROUP BY `user_id`) AS `__ukv` ON `__ukv`.`user_id` = `events`.`user_id`",
     %{"p0" => "discount"}},
    {"session column, implicit alias", "SELECT session.duration FROM events e", [],
     "SELECT `__s`.`duration` FROM events e LEFT JOIN `db`.`sessions` AS `__s` ON `__s`.`session_id` = `e`.`session_id`",
     %{}},
    {"group property", "SELECT groups.company.properties.size FROM events",
     [group_types: %{"company" => 2}],
     "SELECT `__g2`.`size` FROM events LEFT JOIN (SELECT `group_key`, " <>
       "JSONExtract(anyIf(`value`, `key` = {p0:String}), 'Dynamic') AS `size` FROM `db`.`groups` " <>
       "WHERE `group_type_index` = 2 AND `key` IN ({p0:String}) GROUP BY `group_key`) AS `__g2` " <>
       "ON `__g2`.`group_key` = `events`.`group_2`", %{"p0" => "size"}},
    {"inCohort by id", "SELECT count() FROM events WHERE inCohort('#{@coh}')", [],
     "SELECT count() FROM events WHERE (`events`.`user_id` IN (SELECT `user_id` FROM `db`.`cohort_members` " <>
       "WHERE `cohort_id` = {p0:UUID} AND `is_deleted` = 0))", %{"p0" => @u1}},
    {"inCohort by name", "SELECT count() FROM events WHERE inCohort('Power users')",
     [cohorts: [%{id: @coh, name: "Power users"}, %{id: @u2, name: "Other"}]],
     "SELECT count() FROM events WHERE (`events`.`user_id` IN (SELECT `user_id` FROM `db`.`cohort_members` " <>
       "WHERE `cohort_id` = {p0:UUID} AND `is_deleted` = 0))", %{"p0" => @u1}},
    {"prefixed id compared with a UUID column", "SELECT * FROM events WHERE user_id = '#{@usr}'",
     [], "SELECT * FROM events WHERE user_id = {p0:UUID}", %{"p0" => @u2}},
    {"prefixed ids in IN", "SELECT * FROM events WHERE e.session_id NOT IN ('#{@ses}', 'x')", [],
     "SELECT * FROM events WHERE e.session_id NOT IN ({p0:UUID}, 'x')", %{"p0" => @u3}},
    {"prefixed id against a string column stays a string",
     "SELECT * FROM events WHERE distinct_id = '#{@usr}'", [],
     "SELECT * FROM events WHERE distinct_id = '#{@usr}'", %{}},
    {"interval variable",
     "SELECT toStartOfInterval(timestamp, toIntervalDay(1)), {interval} FROM events",
     [variables: %{"interval" => "week"}],
     "SELECT toStartOfInterval(timestamp, toIntervalDay(1)), {p0:String} FROM events",
     %{"p0" => "week"}},
    {"empty filters", "SELECT count() FROM events WHERE {filters}", [variables: %{filters: []}],
     "SELECT count() FROM events WHERE 1", %{}},
    {"user parameters pass through", "SELECT {n:UInt8}, {e:String}",
     [params: %{"n" => 3, "e" => "x"}], "SELECT {n:UInt8}, {e:String}", %{"n" => 3, "e" => "x"}},
    {"subquery scope gets its own join",
     "SELECT plan FROM (SELECT user.properties.plan AS plan FROM events)", [],
     "SELECT plan FROM (SELECT `__up`.`plan` AS plan FROM events " <>
       up(col("p0", "plan"), "{p0:String}") <> ")", %{"p0" => "plan"}},
    {"each UNION member gets its own join",
     "SELECT session.duration FROM events UNION ALL SELECT session.duration FROM events_all", [],
     "SELECT `__s`.`duration` FROM events LEFT JOIN `db`.`sessions` AS `__s` ON `__s`.`session_id` = `events`.`session_id` " <>
       "UNION ALL SELECT `__s`.`duration` FROM events_all LEFT JOIN `db`.`sessions` AS `__s` ON `__s`.`session_id` = `events_all`.`session_id`",
     %{}},
    {"CTE body is a scope",
     "WITH t AS (SELECT properties.$os AS os FROM events) SELECT os FROM t", [],
     "WITH t AS (SELECT `events`.`os` AS os FROM events) SELECT os FROM t", %{}},
    {"join with ON: joins go after it",
     "SELECT session.duration FROM events AS e JOIN users AS u ON u.user_id = e.user_id", [],
     "SELECT `__s`.`duration` FROM events AS e JOIN users AS u ON u.user_id = e.user_id " <>
       "LEFT JOIN `db`.`sessions` AS `__s` ON `__s`.`session_id` = `e`.`session_id`", %{}},
    {"comments are dropped", "SELECT 1 /* SETTINGS */ FROM events -- x", [],
     "SELECT 1   FROM events  ", %{}},
    {"trailing semicolon is dropped", "SELECT 1;  ", [], "SELECT 1", %{}},
    {"format() function is fine", "SELECT format('{} {}', 'a', 'b')", [],
     "SELECT format('{} {}', 'a', 'b')", %{}},
    {"tuple access and quoted names", "SELECT t.1, \"x\" FROM (SELECT tuple(1) AS t, 2 AS x)", [],
     "SELECT t.1, `x` FROM (SELECT tuple(1) AS t, 2 AS x)", %{}}
  ]

  for {name, ketql, opts, sql, params} <- @cases do
    test "translates: #{name}" do
      assert {:ok, %{sql: sql, params: params}} =
               KetQL.translate(unquote(ketql), [database: "db"] ++ unquote(Macro.escape(opts)))

      assert {sql, params} == {unquote(sql), unquote(Macro.escape(params))}
    end
  end

  test "date variables and filters bind as parameters" do
    vars = %{
      "date_from" => "2026-03-01",
      "filters" => [%{"scope" => "event", "prop" => "$os", "op" => "eq", "value" => "iOS"}]
    }

    assert {:ok, %{sql: sql, params: params}} =
             KetQL.translate(
               "SELECT count() FROM events WHERE timestamp >= {date_from} AND {filters}",
               variables: vars
             )

    assert sql ==
             "SELECT count() FROM events WHERE timestamp >= fromUnixTimestamp64Milli({p0:Int64}, 'UTC') AND ((os = {p1:String}))"

    assert params == %{
             "p0" => DateTime.to_unix(~U[2026-03-01 00:00:00Z], :millisecond),
             "p1" => "iOS"
           }
  end

  test "{tz} binds the viewer's zone, else the project's, else UTC (15 §3.8)" do
    q = "SELECT toDayOfWeek(timestamp, 0, {tz}) FROM events"

    assert {:ok, %{sql: sql, params: %{"p0" => "Europe/Rome"}}} =
             KetQL.translate(q, variables: %{"tz" => "Europe/Rome"}, timezone: "Asia/Tokyo")

    assert sql == "SELECT toDayOfWeek(timestamp, 0, {p0:String}) FROM events"
    assert {:ok, %{params: %{"p0" => "Asia/Tokyo"}}} = KetQL.translate(q, timezone: "Asia/Tokyo")
    assert {:ok, %{params: %{"p0" => "UTC"}}} = KetQL.translate(q)

    assert {:error, %Error{message: "{tz} must be an IANA time zone name" <> _}} =
             KetQL.translate(q, variables: %{"tz" => "x'); DROP TABLE t; --"})

    # a typed `{tz:String}` is still the user's own parameter (saved SQL from before `{tz}`)
    assert {:ok, %{sql: "SELECT {tz:String}", params: %{"tz" => "Europe/Paris"}}} =
             KetQL.translate("SELECT {tz:String}", params: %{"tz" => "Europe/Paris"})
  end

  test "referenced views and the source map" do
    assert {:ok, t} =
             KetQL.translate("SELECT user.properties.plan FROM events JOIN users USING (user_id)")

    assert t.referenced_views == ["events", "user_properties_latest", "users"]
    assert KetQL.source_offset(t.source_map, 0) == 0
    # `FROM` is at offset 28 in the source and after the rewritten `__up`.`plan` in the output
    out = :binary.match(t.sql, "FROM") |> elem(0)
    assert KetQL.source_offset(t.source_map, out) == 28
  end

  test "raw mode passes the query through unchanged and still checks it" do
    sql = "SELECT properties.os, {n:UInt8} FROM events WHERE x = 'usr_x' /* c */ ;"

    assert {:ok,
            %{
              sql: "SELECT properties.os, {n:UInt8} FROM events WHERE x = 'usr_x' /* c */ ",
              params: %{"n" => 1}
            }} =
             KetQL.translate(sql, dialect: "clickhouse", params: %{"n" => 1})

    assert {:error, %Error{code: :invalid_input}} =
             KetQL.translate("SELECT 1 SETTINGS readonly = 0", dialect: "clickhouse")

    assert {:error, %Error{message: "unexpected character \"$\""}} =
             KetQL.translate("SELECT properties.$os FROM events", dialect: "clickhouse")

    assert {:error, %Error{message: "parameter {date_from} needs a type" <> _}} =
             KetQL.translate("SELECT {date_from}",
               dialect: "clickhouse",
               variables: %{"date_from" => "2026-01-01"}
             )
  end

  # {query, options, message prefix, column (1-based)}
  @errors [
    {"SELECT 1; SELECT 2", [], "only one statement", 9},
    {"SELECT 1;;", [], "only one statement", 9},
    {"SELECT 1 SETTINGS readonly = 0", [], "SETTINGS is not allowed", 10},
    {"select * from (select 1 settings max_threads = 1)", [], "SETTINGS is not allowed", 25},
    {"SELECT 1 /* x */ SETTINGS a = 1", [], "SETTINGS is not allowed", 18},
    {"SELECT 1 -- x\nSETTINGS a = 1", [], "SETTINGS is not allowed", 1},
    {"SELECT 1 FORMAT JSON", [], "FORMAT is not allowed", 10},
    {"SELECT 1 INTO OUTFILE '/tmp/x'", [], "INTO OUTFILE is not allowed", 10},
    {"SELECT * FROM (EXPLAIN ESTIMATE SELECT 1)", [], "EXPLAIN is not allowed", 16},
    {"EXPLAIN SELECT 1", [], "only a single SELECT", 1},
    {"INSERT INTO events SELECT 1", [], "only a single SELECT", 1},
    {"SET readonly = 0", [], "only a single SELECT", 1},
    {"SHOW DATABASES", [], "only a single SELECT", 1},
    {"DESCRIBE events", [], "only a single SELECT", 1},
    {"SYSTEM FLUSH LOGS", [], "only a single SELECT", 1},
    {"KILL QUERY ALL", [], "only a single SELECT", 1},
    {"DROP TABLE events", [], "only a single SELECT", 1},
    {"  ", [], "query is empty", 1},
    {"SELECT 1 # x", [], "unexpected character", 10},
    {"SELECT 1 /* /* */ SETTINGS x = 1 */", [], "nested comments", 10},
    {"SELECT $$ ' $$ SETTINGS x = 1 -- '", [], "unexpected character", 8},
    {"SELECT 1SETTINGS", [], "malformed number", 8},
    {"SELECT 'abc", [], "unterminated string", 8},
    {"SELECT `abc", [], "unterminated quoted identifier", 8},
    {"SELECT (1", [], "unclosed bracket", 8},
    {"SELECT 1)", [], "unmatched closing bracket", 9},
    {"SELECT {x:String}", [], "no value for parameter x", 8},
    {"SELECT {p0:String}", [params: %{"p0" => "a"}], "parameter name p0 is reserved", 8},
    {"SELECT {x}", [], "parameter {x} needs a type", 8},
    {"SELECT {date_from}", [], "no value for {date_from}", 8},
    {"SELECT {date_to}", [variables: %{"date_to" => "yesterday"}],
     "{date_to} must be an ISO 8601", 8},
    {"SELECT {x:String}", [params: %{"x" => %{"a" => 1}}], "parameter x must be", 8},
    {"SELECT 1 FROM groups WHERE {filters}",
     [
       variables: %{
         "filters" => [%{"scope" => "user", "prop" => "plan", "op" => "eq", "value" => "x"}]
       }
     ], "{filters} on user properties needs a FROM", 28},
    {"SELECT 1 FROM events WHERE {filters}",
     [
       variables: %{
         "filters" => [%{"scope" => "session", "prop" => "nope", "op" => "eq", "value" => "x"}]
       }
     ], "{filters}: unknown session column", 28},
    {"SELECT user.properties.plan", [], "user properties needs a FROM", 8},
    {"SELECT session.duration FROM users", [], "session.* needs a FROM", 8},
    {"SELECT groups.team.properties.size FROM events", [], "unknown group type team", 8},
    {"SELECT 1 FROM events WHERE inCohort('nope')", [], "unknown cohort", 37},
    {"SELECT 1 FROM events WHERE inCohort('a')",
     [cohorts: [%{id: @u1, name: "a"}, %{id: @u2, name: "a"}]], "ambiguous cohort name", 37},
    {"SELECT 1 FROM events WHERE inCohort(1)", [], "inCohort takes one string", 28},
    {"SELECT properties.`a``b` FROM events", [], "invalid property key", 19},
    {"SELECT 1", [dialect: "postgres"], "dialect must be", nil}
  ]

  for {sql, opts, msg, col} <- @errors do
    test "rejects #{inspect(sql)}: #{msg}" do
      assert {:error, %Error{code: :invalid_input, message: m, details: d}} =
               KetQL.translate(unquote(sql), unquote(Macro.escape(opts)))

      assert String.starts_with?(m, unquote(msg)), m
      assert d[:column] == unquote(col)
    end
  end

  test "raw SQL is the active backend's own dialect; another backend's is refused" do
    assert {:error, %Error{message: "dialect must be ketql or clickhouse"}} =
             KetQL.translate("SELECT 1", dialect: "doris")

    assert {:ok, %{sql: "SELECT `a` FROM t"}} =
             Ket.Analytics.with_backend(:doris, fn ->
               KetQL.translate("SELECT `a` FROM t", dialect: "doris")
             end)

    assert {:error, %Error{message: "dialect must be ketql or doris"}} =
             Ket.Analytics.with_backend(:doris, fn ->
               KetQL.translate("SELECT 1", dialect: "clickhouse")
             end)
  end

  test "size, depth, join and key limits" do
    assert {:error, %Error{message: "query is longer than 65536 bytes"}} =
             KetQL.translate("SELECT '" <> String.duplicate("x", 65_536) <> "'")

    deep = "SELECT " <> String.duplicate("(", 65) <> "1" <> String.duplicate(")", 65)
    assert {:error, %Error{message: "query nests deeper than 64 levels"}} = KetQL.translate(deep)
    ok = "SELECT " <> String.duplicate("(", 63) <> "1" <> String.duplicate(")", 63)
    assert {:ok, _} = KetQL.translate(ok)

    union = fn n ->
      Enum.map_join(1..n, " UNION ALL ", fn _ -> "SELECT session.duration FROM events" end)
    end

    assert {:ok, _} = KetQL.translate(union.(16))
    assert {:error, %Error{message: "more than 16 inserted joins"}} = KetQL.translate(union.(17))

    keys = fn n -> Enum.map_join(1..n, ", ", &"user.properties.k#{&1}") end
    assert {:ok, _} = KetQL.translate("SELECT #{keys.(50)} FROM events")

    assert {:error, %Error{message: "more than 50 user, kv and group keys"}} =
             KetQL.translate("SELECT #{keys.(51)} FROM events")
  end

  test "errors carry line and column" do
    assert {:error, %Error{details: %{line: 3, column: 3, position: 23}}} =
             KetQL.translate("SELECT 1\nFROM events\n  SETTINGS x = 1")
  end
end
