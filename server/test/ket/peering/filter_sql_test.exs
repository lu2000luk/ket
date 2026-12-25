defmodule Ket.Peering.FilterSQLTest do
  # A share's row filter as SQL (21 §9.1, #412): on ClickHouse and DuckDB every filter gives the rows the KIR
  # evaluator lets pass; for Doris, which has no server in the tests, the text of the filters and of the scope.
  use Ket.AnalyticsCase, repo: true

  alias Ket.Analytics
  alias Ket.Analytics.Doris
  alias Ket.Analytics.Scope
  alias Ket.Peering.{Filters, FilterSQL}
  alias Ket.Test.PeerWorld

  setup_all do
    %{fx: PeerWorld.analytics()}
  end

  @props [
    %{},
    %{"region" => "eu", "n" => 5, "on" => true},
    %{"region" => "us", "n" => 1.5, "on" => false},
    %{"region" => "EU-west", "n" => "many", "tags" => %{"a" => "x"}},
    %{"region" => "", "n" => -3, "quote" => "it's \\ \"fine\""},
    %{"region" => nil, "n" => 0},
    %{"region" => "zürich", "n" => 1000}
  ]

  @same [
    ~s(props.region == "eu"),
    ~s(props.region != "eu"),
    ~s(props.region in ["eu", "us"]),
    ~s'!(props.region == "eu")',
    ~s(event.name == "a" && props.n > 1),
    ~s(event.name == "b" || props.n >= 5),
    ~s(props.n < 2),
    ~s(props.on == true),
    ~s'has(props.on)',
    ~s'props.region.contains("u")',
    ~s'props.region.startsWith("e")',
    ~s'props.region.endsWith("s")',
    ~s'props.region.lower() == "eu-west"',
    ~s(props.quote == "it's \\\\ \\"fine\\""),
    ~s(props.tags.a == "x"),
    ~s(row.os == "iOS"),
    ~s(row.os != "iOS" && props.n + 1 == 6),
    "true",
    "false"
  ]

  test "the database and the evaluator let the same rows pass" do
    {:ok, org} = Ket.Tenancy.create_org(%{slug: "fsql", name: "F"})
    {:ok, p} = Ket.Tenancy.create_project(%{org_id: org.id, slug: "fsql", name: "F"})

    {:ok, env} =
      Ket.Tenancy.create_environment(%{
        project_id: p.id,
        slug: "fsql",
        name: "F",
        kind: :production
      })

    {:ok, bin} = Ket.ID.decode(env.id, "env")

    rows =
      for {props, i} <- Enum.with_index(@props),
          name <- ["a", "b"],
          do: %{
            "event" => name,
            "uuid" => Ecto.UUID.generate(),
            "properties" => Map.put(props, "$os", if(rem(i, 2) == 0, do: "iOS", else: "Android"))
          }

    Ket.IngestWALMemory.reset()
    rows = PeerWorld.events(env.id, rows)

    for src <- @same do
      assert {:ok, sql} = FilterSQL.compile("events", src), src
      filter = Filters.load("events", src)

      want =
        for r <- rows,
            Filters.passes?(filter, %{
              "event" => %{"name" => r["event"]},
              "props" => Filters.dotted(r["properties"]),
              "row" => %{"os" => r["properties"]["$os"], "event" => r["event"]}
            }),
            do: r["uuid"]

      got =
        PeerWorld.q("SELECT toString(uuid) FROM db.events WHERE env_id = {e:UUID} AND #{sql}", %{
          "e" => Ecto.UUID.load!(bin)
        })

      assert Enum.sort(List.flatten(got)) == Enum.sort(want), "#{src}\n#{sql}"
    end

    # the differences: a stored null is a missing value, and text that is a number counts as one
    {:ok, sql} = FilterSQL.compile("events", "has(props.region)")
    assert [[10]] = PeerWorld.q("SELECT count(*) FROM db.events WHERE #{sql}")
    PeerWorld.events(env.id, [%{"event" => "text", "properties" => %{"n" => "7"}}])
    {:ok, sql} = FilterSQL.compile("events", ~s(event.name == "text" && props.n > 5))
    assert [[1]] = PeerWorld.q("SELECT count(*) FROM db.events WHERE #{sql}")
  end

  test "every kind's columns have a form; what has none is refused when the share is saved" do
    for {kind, src} <- [
          {"traces", ~s(attrs["http.route"] == "/a" && row.duration_ns > 5)},
          {"logs", ~s(row.severity_number >= 17)},
          {"metrics", ~s(resource["service.name"] == "x" || attrs.tenant == "a")},
          {"users", ~s(row.app_user_id != "")}
        ] do
      assert {:ok, sql} = FilterSQL.compile(kind, src), src

      {:ok, _} =
        Analytics.query(
          {"SELECT count(*) FROM #{Analytics.database()}.#{Filters.tables()[kind]} WHERE #{sql}",
           %{}},
          conn: :read
        )
    end

    for {src, why} <- [
          {~s'inCohort("coh_1")', "inCohort()"},
          {~s(props.a == "{x:String}"), "text"},
          {~s'row.ip.inCidr("10.0.0.0/8")', "inCidr()"}
        ] do
      assert {:error, msg} = FilterSQL.compile("events", src)
      assert msg =~ why or msg =~ "unknown" or msg =~ "not", "#{src}: #{msg}"
    end
  end

  test "Doris: the filter, the users and the row policies of a scope" do
    {:ok, sql} =
      Analytics.with_backend(:doris, fn ->
        FilterSQL.compile("events", ~s(props.region == "e'u" && props.n > 5 && row.os == "iOS"))
      end)

    assert sql =~ "cast(`properties`['region'] AS STRING)"
    assert sql =~ "coalesce((" and String.ends_with?(sql, ", false)")
    refute sql =~ "'e'u'"

    env = "00000000-0000-0000-0000-0000000000e1"

    scope = %{
      key: Scope.hash("share"),
      env_id: env,
      tables: %{"events" => sql, "otel_logs" => nil}
    }

    hex = Scope.hex(scope, Doris.Scope.version())
    stmts = Doris.Scope.statements(scope, hex, "pw", database: "ket")
    text = Enum.join(stmts, ";\n")

    for user <- ["ket_shr_#{hex}", "ket_shri_#{hex}"],
        table <- ~w(events otel_logs user_overrides_map) do
      assert Enum.any?(
               stmts,
               &(&1 =~
                   "CREATE ROW POLICY IF NOT EXISTS #{user} ON ket.#{table} AS RESTRICTIVE TO #{user} USING (env_id = '#{env}'")
             ),
             "#{user} #{table}"
    end

    assert text =~
             "ON ket.events AS RESTRICTIVE TO ket_shr_#{hex} USING (env_id = '#{env}' AND (#{sql}))"

    # policies first, then the grants; only the readable tables and views
    last_policy = stmts |> Enum.find_index(&(&1 =~ "CREATE ROW POLICY")) |> Kernel.+(5)
    assert Enum.find_index(stmts, &(&1 =~ "GRANT SELECT_PRIV")) > last_policy
    refute text =~ ".users" or text =~ "GRANT SELECT_PRIV ON ket.sessions"
    # another filter, another set of objects
    assert Scope.hex(put_in(scope.tables["events"], nil), Doris.Scope.version()) != hex

    assert ["DROP USER" <> _, "DROP USER" <> _, "DROP DATABASE" <> _, "DROP ROW POLICY" <> _] =
             Doris.Scope.drop_sql(hex, [{"ket_shr_#{hex}", "events"}], "ket")
  end
end
