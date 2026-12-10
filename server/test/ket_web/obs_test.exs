defmodule KetWeb.ObsTest do
  # #403 (21 §5.3.1, §5.3.2): the Tempo and Jaeger query APIs over the collector fixture's trace on every
  # shared-suite backend (ClickHouse, DuckDB): the requests Grafana's Tempo and Jaeger data sources and Jaeger UI
  # send, auth (Bearer, Basic, X-Scope-OrgID, the path, the obs surface, key kinds), tenancy mismatch, PII masking,
  # rate and API switches, the settings and snippet Ops and the key migration. Keys live in the node's ETS cache.
  use Ket.AnalyticsCase, repo: true

  import Plug.Conn
  import Plug.Test

  alias Ket.{Actor, Keys, Ops, Tenancy}
  alias Ket.Compliance.PII.Policy
  alias Ket.Fixtures.Otlp
  alias Ket.Ingest.Rows
  alias Ket.Keys.Key
  alias Ket.Otel.{Decode, Normalize, Settings}
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, Membership}
  alias KetWeb.PathDispatch

  @trace "5b8efff798038103d269b633813fc60c"

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    %{fx: fx}
  end

  setup %{fx: fx} do
    prev = Application.get_env(:ket, Ket.Obs)
    Application.put_env(:ket, Ket.Obs, query_opts: [conn: fx.r, database: fx.db])

    on_exit(fn ->
      if prev,
        do: Application.put_env(:ket, Ket.Obs, prev),
        else: Application.delete_env(:ket, Ket.Obs)
    end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: prj.id, slug: "prod", name: "P", kind: :custom})

    {:ok, other} =
      Tenancy.create_environment(%{project_id: prj.id, slug: "stg", name: "S", kind: :custom})

    owner = Repo.insert!(%Member{email: "o@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: owner.id, role: "owner"})

    # an hour ago, on a whole minute: ClickHouse drops rows past their TTL
    at = div(System.os_time(:second) - 3600, 60) * 60

    c = %{
      fx: fx,
      org: org,
      env: env,
      other: other,
      at: at,
      owner: %Actor{kind: :member, id: owner.id, org_id: org.id, request_id: "r1"}
    }

    write!(c)

    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: org.id, env_id: env.id, name: "sk"})

    {:ok, sat, _} =
      Keys.issue(%{kind: :sat, org_id: org.id, name: "reader", grants: reader(env.id)})

    Map.merge(c, %{sk: sk, sat: sat})
  end

  defp reader(env_id), do: [%{"perm" => "analytics:read", "envs" => [env_id]}]

  defp write!(c) do
    {:ok, msg} = Decode.decode(:traces, :json, Otlp.json_body(:traces, c.at * 1_000_000_000))

    ctx = %{
      env_id: c.env.id,
      format: :json,
      verified: 1,
      policy: Policy.default(),
      settings: Settings.defaults(),
      retention: %{otel: 14, otel_metrics: 90},
      now_ms: System.os_time(:millisecond)
    }

    %{entries: [e | _] = entries, rejected: 0} = Normalize.run(:traces, msg, ctx)
    table = Rows.table(e)
    {_n, data} = Rows.encode(table, c.env.id, entries)

    :ok =
      Ket.Analytics.insert_encoded("#{c.fx.db}.#{table}", data,
        columns: Rows.columns(table),
        conn: c.fx.w
      )
  end

  defp get(path, headers) do
    headers
    |> Enum.reduce(conn(:get, path), fn {k, v}, conn -> put_req_header(conn, k, v) end)
    |> PathDispatch.call(PathDispatch.init([]))
  end

  defp bearer(key), do: [{"authorization", "Bearer " <> key}]
  defp basic(user, pass), do: [{"authorization", "Basic " <> Base.encode64("#{user}:#{pass}")}]

  defp json!(conn), do: Jason.decode!(conn.resp_body)

  # Tempo takes unix seconds, Jaeger microseconds
  defp secs(c), do: "start=#{c.at - 600}&end=#{c.at + 600}"
  defp micros(c), do: "start=#{(c.at - 600) * 1_000_000}&end=#{(c.at + 600) * 1_000_000}"

  defp tempo(c, path, query, key \\ nil),
    do: get("/obs/v1/tempo#{path}?#{secs(c)}&#{query}", bearer(key || c.sk))

  defp search_ids(c, q, key \\ nil) do
    conn = tempo(c, "/api/search", "q=" <> URI.encode_www_form(q), key)
    assert conn.status == 200, conn.resp_body
    Enum.map(json!(conn)["traces"], & &1["traceID"])
  end

  describe "Tempo (Grafana's Tempo data source)" do
    test "echo, buildinfo and search", c do
      assert %{status: 200, resp_body: "echo"} = get("/obs/v1/tempo/api/echo", bearer(c.sk))
      assert %{"version" => _} = json!(get("/obs/v1/tempo/api/status/buildinfo", bearer(c.sk)))

      conn =
        tempo(
          c,
          "/api/search",
          "q=" <>
            URI.encode_www_form(~s({ resource.service.name = "checkout" })) <> "&limit=20&spss=3"
        )

      assert conn.status == 200
      assert [t] = json!(conn)["traces"]
      assert t["traceID"] == @trace
      assert t["rootServiceName"] == "checkout"
      assert t["rootTraceName"] == "POST /cart/checkout"
      assert t["durationMs"] == 250
      assert [%{"matched" => 3, "spans" => spans}] = t["spanSets"]
      assert length(spans) == 3
    end

    test "filters, structure and pipelines", c do
      for {q, n} <- [
            {~s({ name = "charge card" && status = error }), 1},
            {~s({ status = ok && kind = client }), 0},
            {~s({ span.http.request.method = "POST" && span.http.response.status_code >= 200 }),
             1},
            {~s({ .amount > 10 && .retry = true }), 1},
            {~s({ name =~ "render.*" }), 1},
            {~s({ name =~ "render" }), 0},
            {"{ duration > 200ms }", 1},
            {"{ duration > 1s }", 0},
            {"{ traceDuration >= 250ms }", 1},
            {~s({ rootServiceName = "checkout" }), 1},
            {~s({ kind = server } > { status = error }), 1},
            {~s({ kind = server } > { name = "render receipt" }), 0},
            {~s({ kind = server } >> { name = "render receipt" }), 1},
            {~s({ kind = client } < { kind = server }), 1},
            {~s({ kind = server } && { kind = internal }), 1},
            {~s({ kind = consumer } || { kind = internal }), 1},
            {"{ } | count() > 2", 1},
            {"{ } | count() > 3", 0},
            {"{ } | avg(duration) > 100ms", 1},
            {"{ } | max(duration) < 100ms", 0},
            {~s'{ } | by(resource.service.name) | count() = 3', 1}
          ] do
        assert length(search_ids(c, q)) == n, q
      end
    end

    test "legacy tag search", c do
      q = "tags=" <> URI.encode_www_form("service.name=checkout") <> "&minDuration=100ms"
      assert [%{"traceID" => @trace}] = json!(tempo(c, "/api/search", q))["traces"]
      assert [] = json!(tempo(c, "/api/search", q <> "&maxDuration=10ms"))["traces"]
    end

    test "traces as OTLP JSON and protobuf", c do
      body = json!(get("/obs/v1/tempo/api/traces/#{@trace}", bearer(c.sk)))
      assert [%{"scopeSpans" => [%{"spans" => spans}]} = rs] = body["batches"]
      assert length(spans) == 3

      assert %{"key" => "service.name", "value" => %{"stringValue" => "checkout"}} in rs[
               "resource"
             ]["attributes"]

      v2 = json!(get("/obs/v1/tempo/api/v2/traces/#{@trace}", bearer(c.sk)))
      assert [_] = v2["trace"]["resourceSpans"]

      proto =
        get(
          "/obs/v1/tempo/api/traces/#{@trace}",
          bearer(c.sk) ++ [{"accept", "application/protobuf"}]
        )

      assert proto.status == 200
      assert [ct] = get_resp_header(proto, "content-type")
      assert ct =~ "application/protobuf"
      assert {:ok, %{resource_spans: [_]}} = Decode.decode(:traces, :proto, proto.resp_body)

      assert get("/obs/v1/tempo/api/traces/#{String.duplicate("0", 31)}1", bearer(c.sk)).status ==
               404
    end

    test "tags and tag values", c do
      tags = json!(tempo(c, "/api/v2/search/tags", "scope=span"))["scopes"]
      assert %{"name" => "span", "tags" => span_tags} = Enum.find(tags, &(&1["name"] == "span"))
      assert "http.request.method" in span_tags

      assert %{"tagValues" => [%{"type" => "string", "value" => "checkout"}]} =
               json!(tempo(c, "/api/v2/search/tag/resource.service.name/values", ""))

      names = json!(tempo(c, "/api/v2/search/tag/name/values", ""))["tagValues"]

      assert Enum.map(names, & &1["value"]) == [
               "POST /cart/checkout",
               "charge card",
               "render receipt"
             ]

      assert %{"tagValues" => ["POST"]} =
               json!(tempo(c, "/api/search/tag/http.request.method/values", ""))
    end

    test "metrics: range and instant", c do
      q = "q=" <> URI.encode_www_form("{ } | count_over_time() by (name)") <> "&step=60s"
      conn = tempo(c, "/api/metrics/query_range", q)
      assert conn.status == 200, conn.resp_body
      series = json!(conn)["series"]
      assert length(series) == 3

      assert Enum.all?(
               series,
               &(Enum.map(&1["samples"], fn s -> s["value"] end) |> Enum.sum() == 1)
             )

      q = "q=" <> URI.encode_www_form("{ status = error } | rate()")

      assert [%{"labels" => [], "value" => v}] =
               json!(tempo(c, "/api/metrics/query", q))["series"]

      assert v > 0
    end

    test "an unsupported construct is a 400 naming it", c do
      conn = tempo(c, "/api/search", "q=" <> URI.encode_www_form("{ } &>> { }"))
      assert conn.status == 400
      assert conn.resp_body =~ "unsupported"
      assert conn.resp_body =~ "&>>"
    end
  end

  describe "Jaeger (Jaeger UI and Grafana's Jaeger data source)" do
    defp jaeger(c, path, query \\ ""), do: get("/obs/v1/jaeger#{path}?#{query}", bearer(c.sk))

    test "services and operations", c do
      assert %{"data" => ["checkout"], "errors" => nil} = json!(jaeger(c, "/api/services"))

      assert %{"data" => ops} = json!(jaeger(c, "/api/services/checkout/operations"))
      assert Enum.sort(ops) == ["POST /cart/checkout", "charge card", "render receipt"]

      assert %{"data" => [%{"name" => "POST /cart/checkout", "spanKind" => "server"}]} =
               json!(jaeger(c, "/api/operations", "service=checkout&spanKind=server"))

      assert %{"errors" => [%{"code" => 400}]} = json!(jaeger(c, "/api/operations"))
      assert %{"data" => []} = json!(jaeger(c, "/api/dependencies"))
    end

    test "search and trace", c do
      tags = URI.encode_www_form(~s({"error":"true"}))

      q =
        "service=checkout&operation=#{URI.encode_www_form("charge card")}&tags=#{tags}&#{micros(c)}&limit=20"

      assert %{"data" => [t]} = json!(jaeger(c, "/api/traces", q))
      assert t["traceID"] == @trace
      assert length(t["spans"]) == 3
      assert [%{"serviceName" => "checkout"}] = Map.values(t["processes"])

      charge = Enum.find(t["spans"], &(&1["operationName"] == "charge card"))

      assert %{"refType" => "CHILD_OF", "traceID" => @trace, "spanID" => "eee19b7ec3c1b174"} in charge[
               "references"
             ]

      assert Enum.any?(charge["references"], &(&1["refType"] == "FOLLOWS_FROM"))
      assert charge["duration"] == 190_000
      assert %{"key" => "error", "type" => "bool", "value" => true} in charge["tags"]
      assert [%{"fields" => [%{"key" => "event", "value" => "exception"} | _]}] = charge["logs"]

      assert %{"data" => [_]} = json!(jaeger(c, "/api/traces", "service=checkout&lookback=2h"))

      nested = URI.encode_www_form(~s({"http.method":{"a":1}}))

      assert %{"errors" => [%{"code" => 400}]} =
               json!(jaeger(c, "/api/traces", "service=checkout&tags=#{nested}"))

      assert %{"data" => []} =
               json!(jaeger(c, "/api/traces", "service=checkout&minDuration=1s&#{micros(c)}"))

      assert %{"data" => []} = json!(jaeger(c, "/api/traces", "service=payments&#{micros(c)}"))

      assert %{"data" => [%{"traceID" => @trace, "spans" => [_, _, _]}]} =
               json!(jaeger(c, "/api/traces/#{@trace}"))

      missing = jaeger(c, "/api/traces/#{String.duplicate("0", 31)}1")
      assert missing.status == 404
      assert %{"data" => nil, "errors" => [%{"code" => 404}]} = json!(missing)

      assert %{"errors" => [%{"code" => 400}]} = json!(jaeger(c, "/api/traces", micros(c)))
    end
  end

  describe "auth and tenancy" do
    defp echo(headers, path \\ "/obs/v1/tempo/api/echo"), do: get(path, headers).status

    test "Bearer, Basic, X-Scope-OrgID and the path", c do
      assert echo([]) == 401
      assert echo(bearer("sk_nope")) == 401
      assert echo(bearer(c.sk)) == 200
      assert echo(basic("grafana", c.sk)) == 200
      assert echo(basic(c.env.id, c.sk)) == 200
      assert echo(bearer(c.sk) ++ [{"x-scope-orgid", c.env.id}]) == 200

      # a service account key names its env
      assert echo(bearer(c.sat)) == 400
      assert echo(bearer(c.sat) ++ [{"x-scope-orgid", c.env.id}]) == 200
      assert echo(basic(c.env.id, c.sat)) == 200
      assert echo(bearer(c.sat), "/obs/v1/e/#{c.env.id}/tempo/api/echo") == 200

      assert echo(
               bearer(c.sat) ++ [{"x-scope-orgid", c.other.id}],
               "/obs/v1/e/#{c.env.id}/tempo/api/echo"
             ) == 400
    end

    test "tenancy mismatch is a 403", c do
      assert echo(bearer(c.sk) ++ [{"x-scope-orgid", c.other.id}]) == 403
      assert echo(basic(c.other.id, c.sk)) == 403

      # the reader holds analytics:read in prod only
      conn = get("/obs/v1/jaeger/api/services", bearer(c.sat) ++ [{"x-scope-orgid", c.other.id}])
      assert conn.status == 403
      assert %{"errors" => [%{"code" => 403}]} = json!(conn)
    end

    test "the obs surface and key kinds", c do
      {:ok, rest_only, _} =
        Keys.issue(%{
          kind: :sk,
          org_id: c.org.id,
          env_id: c.env.id,
          name: "rest",
          surfaces: ["rest"]
        })

      assert echo(bearer(rest_only)) == 401

      {:ok, pk, _} = Keys.issue(%{kind: :pk, org_id: c.org.id, env_id: c.env.id, name: "pk"})
      assert echo(bearer(pk)) == 403

      assert %Key{surfaces: surfaces} = Repo.get_by!(Key, name: "reader")
      assert "obs" in surfaces
    end

    test "PII is masked without pii:read, and filtering on it is refused", c do
      h = [{"x-scope-orgid", c.env.id}]

      attrs = fn key ->
        body = json!(get("/obs/v1/tempo/api/traces/#{@trace}", bearer(key) ++ h))
        [%{"scopeSpans" => [%{"spans" => spans}]}] = body["batches"]
        root = Enum.find(spans, &(&1["name"] == "POST /cart/checkout"))
        Map.new(root["attributes"], &{&1["key"], &1["value"]["stringValue"]})
      end

      assert attrs.(c.sk)["enduser.id"] == "user-42"
      assert attrs.(c.sat)["enduser.id"] == "[masked]"

      q = "q=" <> URI.encode_www_form(~s({ span.enduser.id = "user-42" }))
      assert get("/obs/v1/tempo/api/search?#{secs(c)}&#{q}", bearer(c.sat) ++ h).status == 403
      assert get("/obs/v1/tempo/api/search?#{secs(c)}&#{q}", bearer(c.sk)).status == 200
    end
  end

  describe "settings, limits and snippets" do
    defp settings!(c, patch) do
      {:ok, _} = Ops.run("obs_api.settings_update", c.owner, Map.put(patch, "env_id", c.env.id))
    end

    test "rate limit and the API switches", c do
      settings!(c, %{"rate_per_minute" => 1})
      assert echo(bearer(c.sk)) == 200
      conn = get("/obs/v1/tempo/api/echo", bearer(c.sk))
      assert conn.status == 429
      assert [_] = get_resp_header(conn, "retry-after")

      settings!(c, %{"rate_per_minute" => 600, "tempo" => false})
      {:ok, sk2, _} = Keys.issue(%{kind: :sk, org_id: c.org.id, env_id: c.env.id, name: "sk2"})
      assert echo(bearer(sk2)) == 403
      assert get("/obs/v1/jaeger/api/dependencies", bearer(sk2)).status == 200
    end

    test "the settings and connect snippet Ops", c do
      {:ok, s} = Ops.run("obs_api.settings_get", c.owner, %{"env_id" => c.env.id})
      assert s.tempo == true and s.jaeger == true
      assert s.max_traces == 5000

      assert {:error, %Ket.Error{code: :invalid_input}} =
               Ops.run("obs_api.settings_update", c.owner, %{
                 "env_id" => c.env.id,
                 "max_traces" => 0
               })

      {:ok, snip} =
        Ops.run("obs_api.connect_snippet", c.owner, %{
          "env_id" => c.env.id,
          "client" => "grafana",
          "base_url" => "https://ket.example.com"
        })

      assert [%{content: yaml}] = snip.snippets
      assert yaml =~ "https://ket.example.com/obs/v1/e/#{c.env.id}/tempo"
      assert yaml =~ "$KET_OBS_KEY"

      assert {:error, %Ket.Error{code: :invalid_input}} =
               Ops.run("obs_api.connect_snippet", c.owner, %{
                 "env_id" => c.env.id,
                 "client" => "grafana",
                 "base_url" => "javascript:alert(1)"
               })
    end

    test "Op obs.traceql", c do
      input = %{
        "env_id" => c.env.id,
        "query" => ~s({ kind = server } > { status = error }),
        "start" => c.at |> Kernel.-(600) |> DateTime.from_unix!() |> DateTime.to_iso8601(),
        "end" => c.at |> Kernel.+(600) |> DateTime.from_unix!() |> DateTime.to_iso8601()
      }

      opts = [conn: c.fx.r, database: c.fx.db]

      assert {:ok, %{traces: [%{trace_id: @trace}]}} =
               Ops.run("obs.traceql", c.owner, input, opts)

      assert {:ok, %{series: [%{labels: %{"resource.service.name" => "checkout"}}]}} =
               Ops.run(
                 "obs.traceql",
                 c.owner,
                 Map.merge(input, %{
                   "kind" => "metrics",
                   "query" => "{ } | rate() by (resource.service.name)"
                 }),
                 opts
               )
    end
  end

  test "the key migration adds obs to live sk and sat keys with analytics:read", c do
    old = ["rest", "mcp", "git", "sdk"]

    issue = fn attrs ->
      {:ok, _, k} = Keys.issue(Map.merge(%{org_id: c.org.id, surfaces: old}, attrs))
      k.id
    end

    legacy_sk = issue.(%{kind: :sk, env_id: c.env.id, name: "legacy"})
    reader = issue.(%{kind: :sat, name: "r", grants: reader(c.env.id)})
    role = issue.(%{kind: :sat, name: "role", grants: [%{"role" => "viewer", "envs" => "*"}]})

    flags =
      issue.(%{kind: :sat, name: "flags", grants: [%{"perm" => "flags:write", "envs" => "*"}]})

    revoked = issue.(%{kind: :sk, env_id: c.env.id, name: "revoked"})

    Repo.update_all(from(k in Key, where: k.id == ^revoked),
      set: [revoked_at: DateTime.utc_now()]
    )

    mod = Ket.Repo.Migrations.AddObsKeySurface

    unless Code.ensure_loaded?(mod),
      do:
        Code.require_file(
          Path.expand(
            "../../priv/repo/migrations/20261231235000_add_obs_key_surface.exs",
            __DIR__
          )
        )

    mod.migrate(Repo)
    mod.migrate(Repo)

    surfaces = fn id -> Repo.get!(Key, id).surfaces end
    assert surfaces.(legacy_sk) == old ++ ["obs"]
    assert surfaces.(reader) == old ++ ["obs"]
    assert surfaces.(role) == old ++ ["obs"]
    assert surfaces.(flags) == old
    assert surfaces.(revoked) == old
  end
end
