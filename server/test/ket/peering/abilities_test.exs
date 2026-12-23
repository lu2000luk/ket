defmodule Ket.Peering.AbilitiesTest do
  # What a share key can do besides the handshake (21 §9.1, §9.3, #412), on ClickHouse and DuckDB, over real HTTP:
  # row filters hold through insights, SQL, exports and telemetry queries; masking; peers as sources of obs.query;
  # Ops of the peer with the audit on its side. Doris has no server in the tests: its users, policies and filters
  # are the statements of Ket.Peering.FilterSQLTest.
  use Ket.AnalyticsCase, repo: true

  import Ket.Test.PeerWorld, except: [world: 0, world: 1, world: 2]

  alias Ket.{Actor, Error, Keys, Ops}
  alias Ket.Agent.Tools
  alias Ket.Analytics.Schema
  alias Ket.Events.PropertyDefinition
  alias Ket.Insights.Shares
  alias Ket.Ops.Insights.Sources
  alias Ket.Ops.Peering.Calls
  alias Ket.Peering.{Instance, Remote, Scopes}
  alias Ket.Tenancy.{Member, ProjectGrant}
  alias Ket.Test.{PeerInstance, PeerWorld}

  @hidden "zzhidden"

  setup_all do
    %{fx: PeerWorld.analytics()}
  end

  # two rows a filter gives and one it hides, of events, spans, log records and points
  defp seed(c) do
    now = System.os_time(:millisecond)

    sent =
      events(c.remote.env, [
        %{
          "event" => "buy",
          "app_user_id" => "u1",
          "properties" => %{"region" => "eu", "plan" => "pro"}
        },
        %{
          "event" => "buy",
          "app_user_id" => "u2",
          "properties" => %{"region" => "eu", "plan" => "free"}
        },
        %{
          "event" => "buy",
          "app_user_id" => @hidden,
          "properties" => %{"region" => "us", "note" => @hidden}
        },
        %{"event" => "buy", "app_user_id" => @hidden, "properties" => %{"note" => @hidden}}
      ])

    otlp(
      c.remote.env,
      :traces,
      spans([
        {"a1", "1", "shop", %{"tenant" => "a"}, now - 60_000},
        {"a2", "2", @hidden, %{"tenant" => "b"}, now - 60_000}
      ])
    )

    otlp(
      c.remote.env,
      :logs,
      logs([
        {"shop", "paid", %{"tenant" => "a"}, now - 60_000},
        {"shop", @hidden, %{"tenant" => "b"}, now - 60_000}
      ])
    )

    otlp(
      c.remote.env,
      :metrics,
      gauges([
        {"shop", "queue", %{"tenant" => "a"}, 1.0, now - 60_000},
        {@hidden, "queue", %{"tenant" => "b"}, 50.0, now - 60_000}
      ])
    )

    {sent, now}
  end

  @filters %{
    "events" => ~s(props.region == "eu"),
    "traces" => ~s(row.service_name == "shop"),
    "logs" => ~s(attrs.tenant == "a"),
    "metrics" => ~s(resource["service.name"] == "shop")
  }

  defp filtered(extra \\ %{}) do
    c =
      PeerWorld.world(
        Map.merge(
          %{
            "data_kinds" => ~w(events traces logs metrics),
            "row_filters" => @filters,
            "pii" => "raw",
            "sql" => true
          },
          extra
        )
      )

    {sent, now} = seed(c)
    Map.merge(c, %{sent: sent, now: now})
  end

  defp sql(c, query, extra \\ %{}),
    do:
      run(
        c,
        :local,
        "ket_peers.sql",
        Map.merge(%{"integration" => "partner", "query" => query}, extra)
      )

  defp trends(c, series, extra \\ %{}),
    do:
      run(c, :local, "ket_peers.query", %{
        "integration" => "partner",
        "insight" =>
          Map.merge(
            %{
              "kind" => "trends",
              "date_range" => %{"from" => "-2d"},
              "interval" => "day",
              "series" => [series]
            },
            extra
          )
      })

  defp total({:ok, %{"series" => s}}),
    do: for(%{"data" => points} <- s, %{"value" => n} <- points, do: n) |> Enum.sum()

  defp export(c, kind, extra \\ %{}) do
    body =
      Map.merge(
        %{env_id: c.remote.env, kind: kind, from: c.now - 3_600_000, to: c.now + 60_000},
        extra
      )

    Remote.post(inst(c), "export", body)
  end

  @partner %{"sources" => ["partner"]}

  defp obs(c, shape, query, extra \\ %{}) do
    window = %{"from_ms" => c.now - 3_600_000, "to_ms" => c.now + 60_000}

    run(
      c,
      :local,
      "obs.query",
      Map.merge(
        %{"shape" => shape, "query" => Map.merge(window, query)},
        extra
      )
    )
  end

  test "a row the filter leaves out never returns: insight, SQL, export, telemetry", c0 do
    c = filtered()
    native = to_string(c0.backend)

    # insights
    assert total(trends(c, %{"event" => "buy"})) == 2
    # the count of people comes from the same rows, not from an unfiltered aggregate
    assert total(
             trends(c, %{"event" => "buy", "math" => "unique_users"}, %{"interval" => "month"})
           ) == 2

    # SQL, both dialects, and the ways around a WHERE
    count = "SELECT count(*) AS n FROM events"
    assert {:ok, %{rows: [[2]]}} = sql(c, count)
    assert {:ok, %{rows: [[2]]}} = sql(c, count, %{"dialect" => native})

    for q <- [
          "SELECT count(*) AS n FROM events WHERE event = 'buy' OR true",
          "SELECT count(*) AS n FROM (SELECT * FROM events UNION ALL SELECT * FROM events WHERE false) AS u",
          "WITH e AS (SELECT * FROM events) SELECT count(*) AS n FROM e"
        ] do
      assert {:ok, %{rows: [[2]]}} = sql(c, q, %{"dialect" => native}), q
    end

    # what the share does not give at all, the base tables and another scope's objects
    for q <- [
          "SELECT * FROM users",
          "SELECT * FROM sessions",
          "SELECT * FROM #{Ket.Analytics.database()}.events",
          "SELECT * FROM #{Ket.Analytics.database()}.otel_spans",
          "SELECT * FROM ket_sql_#{String.replace(c.remote.uuid, "-", "")}.events"
        ] do
      assert {:error, %Error{} = e} = sql(c, q, %{"dialect" => native}), q
      refute inspect(e) =~ @hidden, q
    end

    # export: rows and hourly counts
    assert {:ok, %{"rows" => rows, "next" => nil}} = export(c, "events")
    eu = c.sent |> Enum.take(2) |> Enum.map(& &1["uuid"]) |> Enum.sort()
    assert rows |> Enum.map(& &1["uuid"]) |> Enum.sort() == eu
    assert {:ok, %{"hours" => hours}} = export(c, "events", %{counts: true})
    assert hours |> Enum.map(& &1["rows"]) |> Enum.sum() == 2

    for kind <- ~w(traces logs metrics) do
      assert {:ok, %{"rows" => [row]}} = export(c, kind), kind
      refute inspect(row) =~ @hidden, kind
    end

    assert {:error, %{code: :upstream_error}} = export(c, "users")

    # telemetry queries: through the spans, not the rollup that has every trace
    assert {:ok, %{result: %{"traces" => [%{"root_service" => "shop"}]}}} =
             obs(c, "trace_search", %{}, @partner)

    assert {:ok, %{result: %{"logs" => [log]}}} = obs(c, "log_search", %{}, @partner)
    assert log["body"] == "paid"

    assert {:ok, %{result: labels}} =
             obs(c, "labels", %{"signal" => "traces", "name" => "service.name"}, @partner)

    refute inspect(labels) =~ @hidden

    other = String.pad_leading("a2", 32, "0")

    assert {:ok, %{result: %{"spans" => []}}} =
             obs(c, "trace_get", %{"trace_id" => other}, @partner)

    # the filter changes with the share, also for a running connection
    :ok =
      update_share(c, %{"row_filters" => Map.put(@filters, "events", ~s(props.plan == "pro"))})

    assert {:ok, %{rows: [[1]]}} = sql(c, count)
    assert {:ok, %{"rows" => [_]}} = export(c, "events")
    # and the objects of the old one go
    Scopes.sweep()
    assert {:ok, %{rows: [[1]]}} = sql(c, count)
  end

  test "ket_shares.preview tests a draft filter on the newest rows and says what refuses an Op",
       _ do
    c = filtered()

    preview = fn params ->
      Ops.run("ket_shares.preview", c.remote.actor, Map.put(params, "org_id", c.remote.org))
    end

    for {kind, filter} <- @filters do
      assert {:ok, %{sample: s, filter_errors: e, variables: vars}} =
               preview.(%{
                 "data_kinds" => [kind],
                 "row_filters" => %{kind => filter},
                 "env_id" => c.remote.env,
                 "sample" => kind
               })

      assert e == %{} and is_map_key(vars, kind)
      expected = if kind == "events", do: {4, 2}, else: {2, 1}
      assert {s.checked, s.passed} == expected, kind
      for %{passes: true, row: row} <- s.rows, do: refute(inspect(row) =~ @hidden)
    end

    # a broken filter is a message, not a failed call
    broken = %{"data_kinds" => ["events"], "row_filters" => %{"events" => "nope =="}}

    assert {:ok, %{sample: nil, filter_errors: %{"events" => _}}} =
             preview.(Map.merge(broken, %{"env_id" => c.remote.env, "sample" => "events"}))

    ops = fn draft, q ->
      {:ok, r} = preview.(Map.merge(%{"q" => q, "data_kinds" => ["flags"]}, draft))
      Map.new(r.ops, &{&1.name, &1.reason})
    end

    assert %{"flags.list" => nil, "flags.create" => "mode"} = ops.(%{}, "flags.")

    assert %{"flags.archive" => "allow_destructive"} =
             ops.(%{"mode" => "read_write", "ops" => ["flags.*"]}, "flags.archive")

    assert ops.(%{}, "members.") == %{}

    # another org's environment
    assert {:error, %{code: :not_found}} =
             preview.(%{"env_id" => c.local.env, "sample" => "events"})
  end

  test "a peer's environment is a source of insights, ad hoc and saved", _ do
    c = filtered()
    {:ok, %{sources: sources}} = run(c, :local, "insights.sources")
    source = "peer:#{c.int}/#{c.remote.env}"
    assert %{name: "partner", kind: "ket"} = Enum.find(sources, &(&1.source == source))

    ast = %{
      "kind" => "trends",
      "date_range" => %{"from" => "-2d"},
      "interval" => "day",
      "series" => [%{"event" => "buy"}],
      "source" => source
    }

    sum = fn %{series: [%{data: points}]} -> points |> Enum.map(& &1.value) |> Enum.sum() end
    assert {:ok, r} = run(c, :local, "insights.query", ast)
    assert sum.(r) == 2

    assert {:ok, %{id: id}} =
             Ops.run("insights.create", c.local.actor, %{
               "project_id" => c.local.project,
               "name" => "theirs",
               "query" => ast
             })

    assert {:ok, saved} = run(c, :local, "insights.run", %{"id" => id})
    assert sum.(saved) == 2

    # a public link shows it like a local insight
    {:ok, %{token: token}} =
      run(c, :local, "shares.create", %{"target_type" => "insight", "target_id" => id})

    {:ok, s} = Shares.authenticate(token)

    visitor = %Actor{
      kind: :share,
      id: s.id,
      org_id: s.org_id,
      env_ids: [s.env_id],
      scopes: ["insights:read"],
      request_id: "r"
    }

    view = %{"token" => token, "env_id" => c.local.env, "tile_id" => "insight"}
    assert {:ok, %{result: shared}} = Ops.run("shares.view", visitor, view)
    assert sum.(shared) == 2

    # another partner of this instance neither sees the source nor asks it
    {:ok, target} = Ops.resolve(:environment, %{env_id: c.local.env})
    partner = %Actor{kind: :peer, org_id: c.local.org}
    {:ok, %{sources: seen}} = Sources.run(partner, %{}, target: target)
    assert seen != [] and not Enum.any?(seen, &String.starts_with?(&1.source, "peer:"))
    assert {:error, %{code: :forbidden}} = Calls.insight(partner, source, ast, target: target)

    # nor does a script reach a peer past its ketPeers grant
    script = %Actor{
      kind: :script,
      org_id: c.local.org,
      scopes: ["insights:read"],
      env_ids: [c.local.env]
    }

    assert {:error, %{code: :forbidden}} = Calls.insight(script, source, ast, target: target)

    # what cannot ask a peer says so instead of counting nothing
    assert {:error, %{details: %{reason: "peer_source"}}} =
             Ket.Insights.run(ast, env_id: c.local.env)
  end

  test "a peer's Op is a read only when it is one here too" do
    assert Calls.risk(%{"name" => "flags.list", "risk" => "read"}) == "read"
    assert Calls.risk(%{"name" => "ket_shares.revoke", "risk" => "read"}) == "irreversible"
    assert Calls.risk(%{"name" => "from.the_future", "risk" => "read"}) == "write"
    assert Calls.risk(%{"name" => "flags.list", "risk" => "destructive"}) == "destructive"
  end

  test "another environment and another share are out of reach", c0 do
    c = filtered(%{"row_filters" => %{}})
    native = to_string(c0.backend)
    events(c.local.env, [%{"event" => "buy", "app_user_id" => @hidden}])

    # without filters: everything of the environment, nothing of the others in the same tables
    assert {:ok, %{rows: [[4]]}} =
             sql(c, "SELECT count(*) AS n FROM events", %{"dialect" => native})

    assert {:ok, %{"rows" => rows}} = export(c, "events")
    assert length(rows) == 4

    body = %{env_id: c.local.env, kind: "events", from: 0, to: c.now}
    assert {:error, e} = Remote.post(inst(c), "export", body)
    assert e.details.remote_details["reason"] == "scope"
  end

  test "SQL needs the switch and raw values; a masked share masks what it gives", c do
    w = filtered(%{"pii" => "masked", "row_filters" => %{}})

    # tagged after the fact, so the stored values are raw
    Repo.insert!(%PropertyDefinition{project_id: w.remote.project, key: "note", pii: "hash"})

    assert {:error, e} = sql(w, "SELECT 1 AS n")
    assert e.message =~ ~s(pii: "raw")

    assert {:error, e} =
             trends(w, %{"event" => "buy"}, %{
               "breakdown" => %{"scope" => "event", "prop" => "note"}
             })

    assert e.message =~ "masks personal data, and the insight reads note"
    assert total(trends(w, %{"event" => "buy"})) == 4

    assert {:ok, %{"rows" => rows}} = export(w, "events")
    assert Enum.count(rows, &(inspect(&1["properties"]) =~ "[pii]")) == 2
    refute inspect(Enum.map(rows, & &1["properties"])) =~ @hidden
    assert Enum.all?(rows, &(&1["ip"] in ["::", nil]))

    assert {:ok, %{"rows" => spans}} = export(w, "traces")
    assert Enum.all?(spans, &(&1["distinct_id"] == ""))

    # what the connection may do is decided here too
    viewer = Repo.insert!(%Member{email: "v@b.c"})
    Repo.insert!(%ProjectGrant{project_id: w.local.project, member_id: viewer.id, role: "viewer"})
    viewer = %Actor{kind: :member, id: viewer.id, org_id: w.local.org}
    input = %{"env_id" => w.local.env, "integration" => "partner", "query" => "SELECT 1 AS n"}
    assert {:error, %{code: :forbidden}} = Ops.run("ket_peers.sql", viewer, input)
    assert is_atom(c.backend)
  end

  test "a tagged URL or referrer is masked in its columns too, under every name", _ do
    w = filtered(%{"pii" => "masked", "data_kinds" => ["events"], "row_filters" => %{}})

    events(w.remote.env, [
      %{
        "event" => "$pageview",
        "app_user_id" => "u9",
        "properties" => %{
          "$current_url" => "https://shop.test/#{@hidden}?utm_source=#{@hidden}&gclid=#{@hidden}",
          "$referrer" => "https://#{@hidden}.test/",
          "$os" => "iOS"
        }
      }
    ])

    for key <- ["$current_url", "$referrer"],
        do: Repo.insert!(%PropertyDefinition{project_id: w.remote.project, key: key, pii: "hash"})

    assert {:ok, %{"rows" => rows}} = export(w, "events")
    assert row = Enum.find(rows, &(&1["event"] == "$pageview"))
    refute inspect(row) =~ @hidden
    assert row["url"] == "" and row["pathname"] == "" and row["referring_domain"] == ""
    assert row["os"] == "iOS"

    for prop <- ~w(url current_url $current_url $pathname utm_source referrer $referring_domain) do
      breakdown = %{"breakdown" => %{"scope" => "event", "prop" => prop}}
      assert {:error, e} = trends(w, %{"event" => "$pageview"}, breakdown), prop
      assert e.message =~ "masks personal data, and the insight reads #{prop}"
    end

    os = %{"breakdown" => %{"scope" => "event", "prop" => "$os"}}
    assert total(trends(w, %{"event" => "$pageview"}, os)) == 1

    paths = fn types ->
      run(w, :local, "ket_peers.query", %{
        "integration" => "partner",
        "insight" => %{
          "kind" => "paths",
          "date_range" => %{"from" => "-2d"},
          "paths" => types
        }
      })
    end

    assert {:error, e} = paths.(%{})
    assert e.message =~ "the insight reads $pathname"
    assert {:ok, _} = paths.(%{"types" => ["event"]})
  end

  test "the sweep keeps the scope of an export of filtered users", ctx do
    c =
      filtered(%{
        "data_kinds" => ["events", "users"],
        "row_filters" => %{"users" => ~s(row.app_user_id == "u1")}
      })

    schemas = fn ->
      if(ctx.backend == :clickhouse,
        do: "SELECT name FROM system.users WHERE startsWith(name, 'ket_shr')",
        else:
          "SELECT DISTINCT schema_name FROM duckdb_schemas() WHERE schema_name LIKE 'ket_shr%'"
      )
      |> q()
      |> List.flatten()
      |> MapSet.new()
    end

    before = schemas.()
    assert {:ok, %{"rows" => [%{"app_user_id" => "u1"}]}} = export(c, "users")
    # beside other tests' users on the same server
    made = MapSet.difference(schemas.(), before)
    assert MapSet.size(made) > 0
    Scopes.sweep()
    assert MapSet.subset?(made, schemas.())
    assert {:ok, %{"rows" => [_]}} = export(c, "users")
  end

  test "export pages without gaps or repeats and stays inside its rate", _ do
    c = PeerWorld.world(%{"limits" => %{"export_rows_per_min" => 100}})
    now = System.os_time(:millisecond)
    c = Map.put(c, :now, now)
    # three at one time: the key orders them
    at = [now - 5000, now - 5000, now - 5000, now - 4000, now - 3000]

    sent =
      events(c.remote.env, Enum.map(at, &%{"event" => "e", "ts" => &1, "app_user_id" => "u"}))

    walk = fn walk, cursor, acc ->
      {:ok, %{"rows" => rows, "next" => next}} =
        export(c, "events", %{cursor: cursor || "0:", limit: 2})

      acc = acc ++ Enum.map(rows, & &1["uuid"])
      if next, do: walk.(walk, next, acc), else: acc
    end

    got = walk.(walk, nil, [])
    assert Enum.sort(got) == sent |> Enum.map(& &1["uuid"]) |> Enum.sort()
    assert length(got) == 5

    # one row, however small the page
    assert {:ok, %{"rows" => [_], "next" => <<_, _::binary>>}} =
             export(c, "events", %{max_bytes: 1024, limit: 1})

    # users as merged rows with their properties, by when they were seen
    events(c.remote.env, [
      %{"event" => "$set", "ts" => now - 2000, "app_user_id" => "u", "set" => %{"plan" => "pro"}}
    ])

    property(c.remote.env, "u", "plan", "pro")

    assert {:ok, %{"rows" => [user]}} = export(c, "users")
    assert user["app_user_id"] == "u" and user["properties"]["plan"] == "pro"

    # what came from another instance goes to nobody else
    Ket.Ingest.ingest_internal(
      c.remote.env,
      %{
        "events" => [
          %{
            "uuid" => Ecto.UUID.generate(),
            "event" => "x",
            "ts" => now - 1000,
            "anonymous_id" => "z"
          }
        ]
      },
      historical: true,
      trust_timestamps: true,
      source: "import:ket"
    )

    flush()
    assert {:ok, %{"rows" => rows}} = export(c, "events")
    refute "x" in Enum.map(rows, & &1["event"])

    results = for _ <- 1..30, do: export(c, "events")
    # tokens come back while it runs, so the last call may pass again
    limited = Enum.find(results, &match?({:error, _}, &1))
    assert {:error, %{code: :rate_limited, details: %{retry_after: s}}} = limited
    assert s > 0
  end

  defp property(env_id, app_user_id, key, value) do
    ids =
      for {id, p} <- [
            {env_id, "env"},
            {Ket.ID.derive_user(env_id, :app_user, app_user_id), "usr"}
          ] do
        {:ok, bin} = Ket.ID.decode(id, p)
        Ecto.UUID.load!(bin)
      end

    now = DateTime.utc_now()
    row = ids ++ [key, Jason.encode!(value), "string", 1, 0, now, Ecto.UUID.generate()]

    :ok =
      Ket.Analytics.insert("user_properties", [row],
        columns: Schema.columns("user_properties"),
        types: Schema.types("user_properties"),
        conn: :write
      )
  end

  test "peers are sources of obs.query, with the state of the connection", _ do
    c = filtered(%{"row_filters" => %{}})

    assert {:ok, %{sources: sources}} = run(c, :local, "obs.sources")

    assert %{type: "peer", signals: ~w(traces logs metrics)} =
             Enum.find(sources, &(&1.name == "partner"))

    # local and remote spans of one trace become one answer
    trace = String.pad_leading("a1", 32, "0")
    otlp(c.local.env, :traces, spans([{"a1", "9", "edge", %{}, c.now - 60_010}]))
    q = %{"trace_id" => trace}
    assert {:ok, out} = obs(c, "trace_get", q)
    assert out.result["spans"] |> Enum.map(& &1["source"]) |> Enum.sort() == ["local", "partner"]

    # a peer that is gone: the rest answers
    PeerInstance.stop(c.peer)

    assert {:ok, out} =
             obs(c, "trace_get", Map.put(q, "from_ms", c.now - 3_000_000))

    assert out.partial
    assert Enum.map(out.result["spans"], & &1["source"]) == ["local"]
    assert %{status: status, error: error} = Enum.find(out.sources, &(&1.name == "partner"))
    assert status != "ok" and is_binary(error)
  end

  describe "ket_peers.op" do
    defp flags(c), do: Ops.run("flags.create", c.remote.actor, flag(c.remote.project, "f1"))

    defp flag(project, key),
      do: %{"project_id" => project, "key" => key, "name" => key, "value_type" => "boolean"}

    defp call(c, op, input, actor \\ nil, extra \\ %{}) do
      input =
        Map.merge(
          %{"env_id" => c.local.env, "integration" => "partner", "op" => op, "input" => input},
          extra
        )

      Ops.run("ket_peers.op", actor || c.local.actor, input)
    end

    defp audited(kind) do
      Repo.all(
        from a in Ket.Audit.Entry,
          where: a.actor_kind == ^kind,
          order_by: [a.inserted_at, a.id],
          select: {a.op, a.actor_id, a.on_behalf_of, a.changes}
      )
    end

    test "runs an Op there: one audit entry with the share as actor, counted once", _ do
      c =
        PeerWorld.world(%{
          "data_kinds" => ["flags"],
          "mode" => "read_write",
          "ops" => ["flags.*"]
        })

      {:ok, _} = flags(c)
      before = length(audited("peer"))

      assert {:ok, %{result: %{"flags" => [%{"key" => "f1"}]}}} =
               call(c, "flags.list", %{"env_id" => c.remote.env})

      assert {:ok, %{result: %{"key" => "f2"}}} =
               call(c, "flags.create", flag(c.remote.project, "f2"))

      me = Instance.id()
      share = c.share

      assert [{"read:flags.list", ^share, ^me, _}, {"flags.create", ^share, ^me, _}] =
               Enum.drop(audited("peer"), before)

      # here: that it was called, not with what
      assert {"read:ket_peers.op", _, _, changes} = List.last(audited("member"))
      assert changes["op"] == [nil, "flags.create"] and changes["integration"] == [nil, "partner"]

      Keys.Cache.flush_usage()

      {:ok, u} =
        Ops.run("ket_shares.usage", c.remote.actor, %{
          "org_id" => c.remote.org,
          "share_id" => c.share
        })

      assert %{calls: 1} = Enum.find(u.ops, &(&1.op == "flags.list"))
      refute Enum.any?(u.ops, &(&1.op == "peering.call"))
    end

    test "the share decides there, the permission here", _ do
      c = PeerWorld.world(%{"data_kinds" => ["flags"], "ops" => ["flags.*"]})
      {:ok, _} = flags(c)

      # not in the list of the share (its mode is read)
      assert {:error, %{code: :not_found} = e} =
               call(c, "flags.create", flag(c.remote.project, "f2"))

      assert e.message =~ "ket_peers.ops lists what it allows"
      # and a caller that ignores the list is refused by the gate, once in the audit
      assert {:error, e} =
               Remote.post(inst(c), "ops/flags.create", %{input: flag(c.remote.project, "f2")})

      assert e.details.remote_details["reason"] == "mode"
      assert {"flags.create", _, _, %{"refused" => [nil, "mode"]}} = last_refused()
      # the protocol's own Ops do not nest
      assert {:error, _} =
               Remote.post(inst(c), "ops/keys.list", %{input: %{org_id: c.remote.org}})

      :ok = update_share(c, %{"mode" => "read_write"})
      handshake(c)
      m = Repo.insert!(%Member{email: "v2@b.c"})
      Repo.insert!(%ProjectGrant{project_id: c.local.project, member_id: m.id, role: "viewer"})
      viewer = %Actor{kind: :member, id: m.id, org_id: c.local.org}

      assert {:error, %{code: :forbidden}} =
               call(c, "flags.create", flag(c.remote.project, "f2"), viewer)

      # a model asks first for what writes there, and not for what reads
      model = %{c.local.actor | via: :mcp}

      assert {:error, %{code: :confirmation_required}} =
               call(c, "flags.create", flag(c.remote.project, "f2"), model)

      assert {:ok, _} = call(c, "flags.list", %{"env_id" => c.remote.env}, model)
      assert {:ok, _} = call(c, "flags.create", flag(c.remote.project, "f2"))
    end

    test "the agent: a peer's read runs, its write is a card, and ask mode refuses it", _ do
      c =
        PeerWorld.world(%{
          "data_kinds" => ["flags"],
          "mode" => "read_write",
          "ops" => ["flags.*"]
        })

      {:ok, _} = flags(c)
      {:ok, op} = Ops.fetch("ket_peers.op")
      me = c.local
      actor = %Actor{kind: :agent, id: "agent", org_id: me.org, on_behalf_of: me.actor.id}
      run = %{id: nil, org_id: me.org, project_id: me.project, env_id: me.env}

      execute = fn mode, op_name, input ->
        ctx = %{
          run: Map.put(run, :mode, mode),
          production: true,
          index: %{"ket_peers_op" => op},
          results: %{},
          actor: actor,
          next_ref: 1
        }

        args = %{"integration" => "partner", "op" => op_name, "input" => input}
        Tools.execute(ctx, "ket_peers_op", args)
      end

      write = flag(c.remote.project, "f2")

      assert {:done, %{"ok" => true}} =
               execute.(:ask, "flags.list", %{"env_id" => c.remote.env})

      assert {:done, %{"ok" => false, "content" => why}} = execute.(:ask, "flags.create", write)
      assert why =~ "would change something on the other Ket instance"

      assert {:pending, %{"op" => "ket_peers.op", "risk" => "write"}} =
               execute.(:auto, "flags.create", write)
    end

    defp last_refused,
      do:
        "peer" |> audited() |> List.last() |> then(fn {op, a, b, ch} -> {trim(op), a, b, ch} end)

    defp trim("read:" <> op), do: op
    defp trim(op), do: op

    test "a peer that changed is asked again with its new schema", _ do
      c = PeerWorld.world(%{"data_kinds" => ["flags"], "ops" => ["flags.list", "flags.get"]})
      {:ok, _} = flags(c)

      # the cached schema is of an older version of the Op
      Repo.update_all(from(s in Ket.Peering.PeerSchema, where: s.op == "flags.list"),
        set: [
          schema_hash: "old",
          spec: %{
            "input_schema" => %{"properties" => %{"gone" => %{}}, "additionalProperties" => false},
            "risk" => "read"
          }
        ]
      )

      assert {:ok, %{result: %{"flags" => [_]}}} =
               call(c, "flags.list", %{"env_id" => c.remote.env, "nonsense" => 1})
    end
  end

  test "the share-key Ops refuse everybody else and a share without the kind", _ do
    c = PeerWorld.world(%{"data_kinds" => ["flags"]})

    for {op, input} <- [
          {"peering.query", %{"sql" => %{"query" => "SELECT 1"}}},
          {"peering.export", %{"kind" => "events", "from" => 0, "to" => 1}},
          {"peering.obs_query", %{"shape" => "log_search"}},
          {"peering.dsr_log", %{}}
        ] do
      assert {:error, %{code: :forbidden}} = run(c, :remote, op, input), op
      path = String.replace_prefix(op, "peering.", "")

      assert {:error, e} = Remote.post(inst(c), path, Map.put(input, "env_id", c.remote.env)), op
      assert e.details.remote_code == "forbidden", op
    end
  end
end
