defmodule Ket.Cloudflare.OtelTest do
  # #580 (28 §4–§6): Cloudflare OTLP destinations through the real edge (KetWeb.PathDispatch), over the node's key
  # cache, rate table, dedupe table and in-memory WAL: not async.
  use Ket.RepoCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ket.{Actor, Analytics, Error, IngestWALMemory, Keys, Ops, Tenancy}
  alias Ket.Audit.Entry
  alias Ket.Cloudflare.{Destination, Destinations, State}
  alias Ket.Fixtures.Cloudflare, as: Fixtures
  alias Ket.Ingest.{RateLimit, Rows}
  alias Ket.Otel.Decode
  alias Ket.Tenancy.{Member, Membership}
  alias Ket.Test.Golden

  @ray "8f3a1c2d4e5f6071"

  setup do
    boot = Application.get_env(:ket, :boot, [])
    Application.put_env(:ket, :boot, Keyword.put(boot, :public_url, "https://ket.example.com"))
    on_exit(fn -> Application.put_env(:ket, :boot, boot) end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "shop", name: "Shop"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: prj.id, slug: "live", name: "L", kind: :custom})

    owner = Repo.insert!(%Member{email: "o@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: owner.id, role: "owner"})

    IngestWALMemory.reset()
    :ets.delete_all_objects(RateLimit.table())
    :ets.delete_all_objects(State.table())

    c = %{
      org: org,
      prj: prj,
      env: env,
      owner: %Actor{kind: :member, id: owner.id, org_id: org.id, request_id: "r1"}
    }

    {:ok, %{destinations: [traces, logs]}} = run(c, "create")
    Map.merge(c, %{traces: traces, logs: logs})
  end

  defp run(c, op, input \\ %{}, actor \\ nil),
    do:
      Ops.run(
        "cloudflare_destinations." <> op,
        actor || c.owner,
        input |> Map.new(fn {k, v} -> {to_string(k), v} end) |> Map.put("env_id", c.env.id)
      )

  defp run!(c, op, input \\ %{}) do
    {:ok, out} = run(c, op, input)
    out
  end

  defp post!(path, key, body, headers \\ []) do
    [{"content-type", "application/json"}, {"authorization", "Bearer " <> key} | headers]
    |> Enum.reduce(conn(:post, path, body), fn {k, v}, conn -> put_req_header(conn, k, v) end)
    |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))
  end

  defp send!(signal, dest, body, headers \\ []),
    do: post!("/otlp/v1/#{signal}", dest.token, body, headers)

  defp entries, do: IngestWALMemory.appended() |> Enum.flat_map(&elem(&1, 1))
  defp columns, do: Enum.map(entries(), &elem(&1, 1))
  defp get!(c, dest), do: run!(c, "get", id: dest.id)

  defp key(id), do: Repo.get!(Keys.Key, id)

  test "create: one bound key per signal, names for Cloudflare, tokens once", c do
    assert %{name: "ket-live-traces", signal: "traces", mode: "paste"} = c.traces
    assert %{name: "ket-live-logs", signal: "logs"} = c.logs
    assert c.traces.endpoint == "https://ket.example.com/otlp/v1/traces"
    assert "Bearer " <> token = c.traces.header
    assert token == c.traces.token and token =~ ~r/\Aket_sk_/

    k = key(c.traces.key_id)
    assert {k.kind, k.surfaces, k.grants} == {:sk, ["sdk"], nil}
    assert k.binding == %{"kind" => "cloudflare_destination", "id" => c.traces.id}
    assert k.name == "Cloudflare: ket-live-traces"

    # never again, and not in the audit log
    assert %{destinations: rows, next: nil} = run!(c, "list")
    assert Enum.map(rows, & &1.name) == ["ket-live-traces", "ket-live-logs"]
    refute inspect(rows) =~ token
    refute inspect(Repo.all(Entry)) =~ token
    refute get!(c, c.traces) |> Map.has_key?(:token)
    assert [%{signal: "logs"}] = run!(c, "list", signal: "logs").destinations

    # names are unique per Cloudflare account: another project's env of the same slug gets its project's slug
    {:ok, p2} = Tenancy.create_project(%{org_id: c.org.id, slug: "blog", name: "Blog"})

    {:ok, e2} =
      Tenancy.create_environment(%{project_id: p2.id, slug: "live", name: "L", kind: :custom})

    assert %{destinations: [%{name: "ket-blog-live-traces"}]} =
             run!(%{c | env: e2}, "create", signals: ["traces"])

    assert %{destinations: [%{name: "ket-shop-live-logs"}]} = run!(c, "create", signals: ["logs"])

    assert {:error, %Error{code: :invalid_input}} = run(c, "create", name: "Not Valid")
    assert {:error, %Error{}} = run(c, "create", name: "ket-live")
  end

  test "both JSON name forms, gzip and plain, land with the mapped fields", c do
    run!(c, "update", id: c.traces.id, service_map: %{"shop-api" => "api"})

    for {form, gzip?} <- [camel: false, camel: true, snake: false, snake: true] do
      # another timestamp: the same body again would be a resend
      at = 1_793_491_200_000_000_000 + System.unique_integer([:positive]) * 1_000_000
      IngestWALMemory.reset()
      body = Fixtures.body(:traces, form, at)

      conn =
        if gzip?,
          do: send!(:traces, c.traces, :zlib.gzip(body), [{"content-encoding", "gzip"}]),
          else: send!(:traces, c.traces, body)

      assert {conn.status, conn.resp_body} == {200, "{}"}
      spans = Map.new(columns(), &{&1.name, &1})
      assert map_size(spans) == 5

      root = spans["fetch"]
      assert root.service_name == "api"
      assert {root.kind, root.status_code, root.status_message} == {2, 2, "exceededCpu"}
      assert root.duration_ns == 52_000_000
      assert root.distinct_id == "user-42"
      assert root.source == "cloudflare" and root.integration_id == <<0::128>>
      attrs = Jason.decode!(root.attrs)
      assert attrs["cloudflare.colo"] == "AMS" and attrs["cloudflare.cpu_time_ms"] == 50

      res = Jason.decode!(root.resource_attrs)
      assert res["service.name"] == "api"
      assert res["ket.cf.destination"] == c.traces.id
      assert res["cloud.platform"] == "cloudflare.workers"

      # no script name of its own: the invocation's; and the invocation's ray id
      kv = spans["KV GET"]
      assert {kv.service_name, kv.status_code} == {"api", 0}
      assert Jason.decode!(kv.attrs)["cloudflare.ray_id"] == @ray
      assert Jason.decode!(kv.attrs)["cloudflare.binding.type"] == "KV"

      sub = spans["GET api.example.com"]
      assert {sub.status_code, sub.status_message} == {2, "bad gateway"}
      assert Jason.decode!(sub.attrs)["cloudflare.ray_id"] == @ray

      cron = spans["scheduled"]
      assert {cron.service_name, cron.status_code} == {"image-resizer", 1}
      refute Jason.decode!(cron.attrs) |> Map.has_key?("cloudflare.ray_id")

      assert spans["queue"].service_name == "cloudflare-worker"
    end

    IngestWALMemory.reset()
    assert send!(:logs, c.logs, Fixtures.body(:logs, :snake)).status == 200
    [loaded, failed, invocation, warn] = columns()

    assert {loaded.body, loaded.severity_number, loaded.service_name} ==
             {"cart loaded", 9, "shop-api"}

    assert Jason.decode!(loaded.attrs)["cloudflare.ray_id"] == @ray
    assert loaded.trace_id == "7b2f9c0d1e3a4b5c6d7e8f9012345678"
    assert Jason.decode!(failed.body) == %{"reason" => "stock unavailable", "status" => 503}
    assert failed.severity_number == 17

    assert Jason.decode!(invocation.attrs)["$cloudflare.$metadata.type"] == "cf-worker-event"
    assert {warn.service_name, warn.trace_id, warn.source} == {"image-resizer", "", "cloudflare"}
  end

  # Doris has no server in the tests (R-25): what the batcher would load into it is its proof
  # (without the columns that differ per run; user_id derives from the env id)
  test "the Doris load of the mapped rows", c do
    for {signal, dest, table} <- [
          {:traces, c.traces, :otel_spans},
          {:logs, c.logs, :otel_logs}
        ] do
      IngestWALMemory.reset()
      assert send!(signal, dest, Fixtures.body(signal, :snake)).status == 200

      {_, lines} =
        Analytics.with_backend(:doris, fn -> Rows.encode(table, c.env.id, entries()) end)

      text =
        lines
        |> String.split("\n", trim: true)
        |> Enum.map_join("\n", fn line ->
          row = Jason.decode!(line)

          for {column, i} <- Enum.with_index(Rows.columns(table)),
              v = row["c#{i}"],
              v not in [nil, "", 0, "{}", "[]"] and column not in ~w(env_id user_id ingested_at),
              into: "",
              do: "#{column}: #{v |> Jason.encode!() |> String.replace(dest.id, "<cfd>")}\n"
        end)

      Golden.text!("doris", "cloudflare", "#{table}.txt", text)
    end
  end

  test "protobuf is mapped like JSON", c do
    msg = %{
      resource_spans: [
        %{
          scope_spans: [
            %{
              spans: [
                %{
                  trace_id: <<1::128>>,
                  span_id: <<1::64>>,
                  name: "fetch",
                  start_time_unix_nano: 1_793_491_200_000_000_000,
                  attributes: [
                    %{key: "faas.name", value: %{value: {:string_value, "edge"}}},
                    %{key: "cloudflare.outcome", value: %{value: {:string_value, "exception"}}}
                  ]
                }
              ]
            }
          ]
        }
      ]
    }

    conn =
      send!(:traces, c.traces, Decode.encode(:traces, msg), [
        {"content-type", "application/x-protobuf"}
      ])

    assert conn.status == 200
    assert [%{service_name: "edge", status_code: 2, status_message: "exception"}] = columns()

    # a resend is answered in the request's format too
    again =
      send!(:traces, c.traces, Decode.encode(:traces, msg), [
        {"content-type", "application/x-protobuf"}
      ])

    assert again.status == 200
    assert [_] = columns()
    assert ["application/x-protobuf" <> _] = get_resp_header(again, "content-type")
    assert Decode.decode_response(:traces, :proto, again.resp_body) == {0, ""}
  end

  test "malformed ids still fail, and junk is no crash", c do
    bad = String.replace(Fixtures.body(:traces), "a1b2c3d4e5f60719", "not-a-span-id")
    conn = send!(:traces, c.traces, bad)
    assert conn.status == 200

    assert %{"partialSuccess" => %{"rejectedSpans" => 1, "errorMessage" => m}} =
             Jason.decode!(conn.resp_body)

    assert m =~ "valid trace or span id"
    assert length(entries()) == 4

    assert send!(:traces, c.traces, "{nope").status == 400
    assert send!(:traces, c.traces, ~s({"resourceSpans":{"a":1}})).status == 200

    for body <- [
          ~s({"resourceSpans":[1,{"scopeSpans":[null,{"spans":[7,{"attributes":"x"}]}]}]}),
          ~s({"resourceSpans":[{"resource":"x","scopeSpans":[{"spans":[{"attributes":[1,{"key":2}]}]}]}]})
        ] do
      assert send!(:traces, c.traces, body).status == 200
    end

    assert length(entries()) == 4
    State.flush()
    assert %{last_error: e, counters: %{rejected: r}} = get!(c, c.traces)
    assert e =~ "malformed JSON" and r >= 1
  end

  test "a bound key works on its own path only", c do
    token = c.traces.token

    conn = post!("/otlp/v1/logs", token, Fixtures.body(:logs))
    assert conn.status == 403
    assert conn.resp_body =~ "takes traces only"
    assert conn.resp_body =~ "https://ket.example.com/otlp/v1/traces"
    assert post!("/otlp/v1/metrics", token, ~s({"resourceMetrics":[]})).status == 403
    assert post!("/i/v1/batch", token, ~s({"events":[]})).status == 401
    assert post!("/f/v1/evaluate", token, ~s({})).status == 401
    assert post!("/ai/v1/chat/completions", token, ~s({"model":"x","messages":[]})).status == 401
    assert post!("/mcp", token, ~s({"jsonrpc":"2.0","id":1,"method":"initialize"})).status == 401

    api =
      conn(:get, "/api/v1/environments/#{c.env.id}/cloudflare/destinations")
      |> put_req_header("authorization", "Bearer " <> token)
      |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))

    assert api.status == 401

    assert Keys.authenticate_public(token) == :error

    for s <- [nil, "rest", "mcp", "git", "sdk", "obs"],
        do: assert(Keys.authenticate(token, s) == :error)

    # OTLP/gRPC looks keys up like this
    assert {:error, %Error{code: :unauthenticated}} = Ket.Otel.authenticate(token, :traces, nil)
    assert entries() == []

    # a normal key is no bound key
    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: c.org.id, env_id: c.env.id, name: "sk"})
    assert Keys.authenticate_bound(sk, nil) == :error
    assert Keys.authenticate_bound(nil, nil) == :error
    assert {:ok, %{binding: %{"id" => id}}} = Keys.authenticate_bound(token, nil)
    assert id == c.traces.id

    # the refusal shows on the destination
    State.flush()

    assert %{last_error: "The destination ket-live-traces takes traces only" <> _} =
             get!(c, c.traces)
  end

  test "the binding cannot be widened, dropped or rotated away", c do
    k = key(c.traces.key_id)
    assert {:error, %Ecto.Changeset{}} = Keys.update(k, %{surfaces: ["sdk", "rest"]})

    assert {:error, %Ecto.Changeset{}} =
             Keys.update(k, %{grants: [%{"perm" => "flags:read", "envs" => "*"}]})

    ids = %{"org_id" => c.org.id, "key_id" => k.id}
    assert {:error, %Error{message: m}} = Ops.run("keys.rotate", c.owner, ids)
    assert m =~ "cloudflare_destinations.rotate_key"

    assert {:ok, %{binding: %{"kind" => "cloudflare_destination"}}} =
             Ops.run("keys.get", c.owner, ids)

    assert {:ok, %{allowed: false, reason: r}} =
             Ops.run(
               "keys.check",
               c.owner,
               Map.merge(ids, %{"op" => "flags.list", "surface" => "rest", "ip" => "1.2.3.4"})
             )

    assert r =~ "bound to one ingest path"

    for {kind, extra} <- [pk: %{}, sk: %{surfaces: ["rest"]}, sk: %{binding: %{"kind" => "x"}}] do
      attrs = %{
        kind: kind,
        org_id: c.org.id,
        env_id: c.env.id,
        name: "x",
        surfaces: ["sdk"],
        binding: %{"kind" => "cloudflare_logpush", "id" => "cfj_x"}
      }

      assert {:error, %Ecto.Changeset{}} = Keys.issue(Map.merge(attrs, extra))
    end

    # a Logpush key (#582) is refused on the OTLP path
    {:ok, logpush, _} =
      Keys.issue(%{
        kind: :sk,
        org_id: c.org.id,
        env_id: c.env.id,
        name: "lp",
        surfaces: ["sdk"],
        binding: %{"kind" => "cloudflare_logpush", "id" => "cfj_x"}
      })

    assert post!("/otlp/v1/traces", logpush, Fixtures.body(:traces)).status == 403
  end

  test "Cloudflare's empty preflight answers {} and marks the destination verified", c do
    assert get!(c, c.traces).verified_at == nil
    conn = send!(:traces, c.traces, ~s({"resourceSpans": []}))
    assert {conn.status, conn.resp_body} == {200, "{}"}
    assert entries() == []
    assert %DateTime{} = at = get!(c, c.traces).verified_at

    # not a resend: the preflight may repeat, and verified_at is the first one
    assert send!(:traces, c.traces, ~s({"resourceSpans": []})).status == 200
    State.flush()

    assert %{verified_at: ^at, last_delivery_at: %DateTime{}, counters: n} = get!(c, c.traces)
    assert %{requests: 2, items: 0, deduped: 0} = n
    assert get!(c, c.logs).verified_at == nil
  end

  test "a resent request writes nothing, in any encoding; a failed write is not remembered", c do
    body = Fixtures.body(:traces)
    IngestWALMemory.fail(true)
    assert send!(:traces, c.traces, body).status == 503
    IngestWALMemory.fail(false)

    assert send!(:traces, c.traces, body).status == 200
    assert length(entries()) == 5
    again = send!(:traces, c.traces, :zlib.gzip(body), [{"content-encoding", "gzip"}])
    assert {again.status, again.resp_body} == {200, "{}"}
    assert length(entries()) == 5

    State.flush()
    assert %{requests: 2, items: 5, deduped: 1} = get!(c, c.traces).counters

    # per destination, and off with 0
    %{destinations: [other]} = run!(c, "create", signals: ["traces"], name: "second")
    assert send!(:traces, other, body).status == 200
    assert length(entries()) == 10

    Application.put_env(
      :ket,
      :boot,
      Keyword.put(Application.get_env(:ket, :boot), :cloudflare_dedupe_s, 0)
    )

    assert send!(:traces, other, body).status == 200
    assert length(entries()) == 15
  end

  test "over the destination's limit Ket answers 429 and stores nothing", c do
    run!(c, "update", id: c.traces.id, items_per_min: 5)
    assert send!(:traces, c.traces, Fixtures.body(:traces)).status == 200
    IngestWALMemory.reset()

    conn = send!(:traces, c.traces, Fixtures.body(:traces, :snake))
    assert conn.status == 429
    assert [retry] = get_resp_header(conn, "retry-after")
    assert String.to_integer(retry) > 0
    assert conn.resp_body =~ "5 items per minute"
    assert entries() == []

    # the other destination has its own
    assert send!(:logs, c.logs, Fixtures.body(:logs)).status == 200

    State.flush()
    assert %{counters: %{limited: 5}, last_error: "The destination" <> _} = get!(c, c.traces)

    # null goes back to the instance default
    assert %{items_per_min: 200_000, items_per_min_default: true} =
             run!(c, "update", id: c.traces.id, items_per_min: nil)
  end

  test "items the WAL did not take are not charged: the resend is stored", c do
    run!(c, "update", id: c.traces.id, items_per_min: 5)
    body = Fixtures.body(:traces)

    IngestWALMemory.fail(true)
    assert send!(:traces, c.traces, body).status == 503
    IngestWALMemory.fail(false)
    IngestWALMemory.set_pressure(true)
    assert send!(:traces, c.traces, body).status == 503
    IngestWALMemory.set_pressure(false)

    assert send!(:traces, c.traces, body).status == 200
    assert length(entries()) == 5
    # given back once each, not more
    assert send!(:traces, c.traces, Fixtures.body(:traces, :snake)).status == 429
  end

  test "sampling keeps whole traces and every error", c do
    run!(c, "update", id: c.traces.id, sample_ratio: 0)
    run!(c, "update", id: c.logs.id, sample_ratio: 0)
    assert send!(:traces, c.traces, Fixtures.body(:traces)).status == 200
    assert columns() |> Enum.map(& &1.name) |> Enum.sort() == ["GET api.example.com", "fetch"]

    IngestWALMemory.reset()
    assert send!(:logs, c.logs, Fixtures.body(:logs)).status == 200
    assert [%{severity_number: 17}] = columns()

    State.flush()
    assert %{items: 2, sampled: 3, rejected: 0} = get!(c, c.traces).counters

    # the same trace has the same fate on every request
    run!(c, "update", id: c.traces.id, sample_ratio: 0.5)

    kept =
      for i <- 1..40 do
        IngestWALMemory.reset()
        trace = Base.encode16(<<i::128>>, case: :lower)

        span = fn n ->
          %{
            traceId: trace,
            spanId: Base.encode16(<<n::64>>, case: :lower),
            startTimeUnixNano: "1"
          }
        end

        body = fn ns ->
          Jason.encode!(%{resourceSpans: [%{scopeSpans: [%{spans: Enum.map(ns, span)}]}]})
        end

        assert send!(:traces, c.traces, body.([1, 2])).status == 200
        assert send!(:traces, c.traces, body.([3])).status == 200
        n = length(entries())
        assert n in [0, 3]
        n
      end

    assert Enum.sum(kept) in 15..105
  end

  test "rotation: both keys work in the grace; 0 ends the old one; a revoked key is replaced",
       c do
    old = c.traces
    assert %{token: t2, key_id: k2} = new = run!(c, "rotate_key", id: old.id)
    assert k2 != old.key_id and new.header == "Bearer " <> t2
    assert key(k2).binding == %{"kind" => "cloudflare_destination", "id" => old.id}
    assert send!(:traces, old, ~s({"resourceSpans":[]})).status == 200
    assert send!(:traces, new, ~s({"resourceSpans":[]})).status == 200

    newest = run!(c, "rotate_key", id: old.id, grace_s: 0)
    assert send!(:traces, new, ~s({"resourceSpans":[]})).status == 401
    assert send!(:traces, newest, ~s({"resourceSpans":[]})).status == 200

    {:ok, _} =
      Ops.run("keys.revoke", c.owner, %{"org_id" => c.org.id, "key_id" => newest.key_id})

    assert send!(:traces, newest, ~s({"resourceSpans":[]})).status == 401
    assert %{key_live: false} = get!(c, old)
    assert Enum.any?(run!(c, "guide").notes, &(&1 =~ "revoked"))
    assert %{key_live: true} = last = run!(c, "rotate_key", id: old.id)
    assert send!(:traces, last, ~s({"resourceSpans":[]})).status == 200

    # deleting revokes every key of the destination, the one still in its grace too
    assert {:ok, %{key_live: false}} = run(c, "delete", id: old.id)
    assert send!(:traces, last, ~s({"resourceSpans":[]})).status == 401
    assert send!(:traces, old, ~s({"resourceSpans":[]})).status == 401
    assert {:error, %Error{code: :not_found}} = run(c, "get", id: old.id)
  end

  test "destinations of another env are out of reach; the env's cap holds; writes need keys:write",
       c do
    {:ok, e2} =
      Tenancy.create_environment(%{project_id: c.prj.id, slug: "dev", name: "D", kind: :custom})

    other = %{c | env: e2}
    assert {:error, %Error{code: :not_found}} = run(other, "get", id: c.traces.id)

    assert {:error, %Error{code: :not_found}} =
             run(other, "update", id: c.traces.id, sample_ratio: 0)

    assert {:error, %Error{code: :not_found}} = run(other, "rotate_key", id: "nope")
    assert %{destinations: []} = run!(other, "list")

    boot = Application.get_env(:ket, :boot)
    Application.put_env(:ket, :boot, Keyword.put(boot, :cloudflare_max_destinations, 3))

    assert {:error, %Error{code: :conflict, details: %{limit: 3}}} =
             run(c, "create", name: "more")

    assert Repo.aggregate(Destination, :count) == 2

    limited = %{c.owner | grants: %{"x" => []}}
    assert {:error, %Error{code: :forbidden}} = run(c, "create", %{signals: ["logs"]}, limited)
  end

  test "the guide fills in the names, before and after creation", c do
    g = run!(c, "guide")
    assert [%{type: "Traces", name: "ket-live-traces"} = card, %{type: "Logs"}] = g.destinations
    assert card.header_value =~ ~r/\ABearer ket_sk_.{5}…\z/
    refute inspect(g) =~ c.traces.token

    assert g.wrangler_toml == """
           [observability]
           enabled = true

           [observability.traces]
           enabled = true
           destinations = ["ket-live-traces"]
           head_sampling_rate = 1
           persist = false

           [observability.logs]
           enabled = true
           destinations = ["ket-live-logs"]
           head_sampling_rate = 1
           persist = false
           invocation_logs = true
           """

    assert Jason.decode!(g.wrangler_jsonc) == %{
             "observability" => %{
               "enabled" => true,
               "traces" => %{
                 "enabled" => true,
                 "destinations" => ["ket-live-traces"],
                 "head_sampling_rate" => 1,
                 "persist" => false
               },
               "logs" => %{
                 "enabled" => true,
                 "destinations" => ["ket-live-logs"],
                 "head_sampling_rate" => 1,
                 "persist" => false,
                 "invocation_logs" => true
               }
             }
           }

    assert length(g.notes) == 1

    g =
      run!(c, "guide",
        id: c.traces.id,
        persist: true,
        head_sampling_rate: 0.05,
        invocation_logs: false
      )

    assert g.wrangler_toml =~ "head_sampling_rate = 0.05\npersist = true"
    refute g.wrangler_toml =~ "observability.logs"
    assert Enum.any?(g.notes, &(&1 =~ "stores the data too"))

    # nothing created yet, a private URL, OTLP off
    {:ok, e2} =
      Tenancy.create_environment(%{project_id: c.prj.id, slug: "dev", name: "D", kind: :custom})

    {:ok, _} =
      Ops.run("otel_settings.update", c.owner, %{"env_id" => e2.id, "enabled" => false})

    boot = Application.get_env(:ket, :boot)
    Application.put_env(:ket, :boot, Keyword.put(boot, :public_url, "http://localhost:4000"))
    g = run!(%{c | env: e2}, "guide")

    assert [%{id: nil, name: "ket-dev-traces", header_value: "Bearer ket_sk_…"}, _] =
             g.destinations

    notes = Enum.join(g.notes, "\n")

    for s <- ["Create the destinations first", "KET_PUBLIC_URL", "otel_settings.update"],
        do: assert(notes =~ s)
  end

  test "delivery counters survive a failed write", c do
    State.count(c.traces.id, %{requests: 2, items: 7})
    State.delivered(c.traces.id)
    State.error(c.traces.id, "boom")
    State.flush()
    assert %{counters: %{requests: 2, items: 7}, last_error: "boom"} = get!(c, c.traces)

    # nothing left to add
    State.flush()
    assert %{counters: %{requests: 2, items: 7}} = get!(c, c.traces)
    assert {:ok, %Destination{}} = Destinations.fetch(c.traces.id)
  end

  test "an environment in maintenance also answers 503 to a bound key", c do
    on_exit(fn -> Ket.Maintenance.apply_state(%{instance: nil, envs: %{}}) end)
    {:ok, _} = Ket.Maintenance.set({:env, c.env.id}, true, "test", "restore")
    assert send!(:traces, c.traces, Fixtures.body(:traces)).status == 503
  end
end
