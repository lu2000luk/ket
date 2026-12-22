defmodule Ket.Peering.SharesTest do
  # The remote side of Ket-to-Ket (21 §8.1-§8.2, §8.4, #411) over real HTTP: `ket_shares.*`, the share key and what
  # it may call. Shares the rate-limit table and instance settings: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Ops, Peering, Tenancy}
  alias Ket.Ingest.RateLimit
  alias Ket.Keys.Cache
  alias Ket.Ops.PeerSchemas
  alias Ket.Peering.{Client, Instance}
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}
  alias Ket.Test.PeerInstance

  setup do
    :ets.delete_all_objects(RateLimit.table())
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "shop", name: "Shop"})
    {:ok, p2} = Tenancy.create_project(%{org_id: org.id, slug: "blog", name: "Blog"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: p.id, slug: "prod", name: "P", kind: :production})

    {:ok, env2} =
      Tenancy.create_environment(%{project_id: p2.id, slug: "prod", name: "P", kind: :production})

    Instance.forget()
    peer = PeerInstance.start()
    on_exit(fn -> PeerInstance.stop(peer) end)

    admin = member(org, "admin")

    {:ok, _} =
      Ops.run("flags.create", admin, %{
        "project_id" => p.id,
        "key" => "f1",
        "name" => "f1",
        "value_type" => "boolean"
      })

    %{org: org, p: p, env: env.id, p2: p2, env2: env2.id, admin: admin, peer: peer}
  end

  defp member(org, role) do
    mem = Repo.insert!(%Member{email: "m#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: mem.id, role: role})
    %Actor{kind: :member, id: mem.id, org_id: org.id, request_id: "req-1"}
  end

  defp op(c, name, params \\ %{}, actor \\ nil),
    do: Ops.run(name, actor || c.admin, Map.put(params, "org_id", c.org.id))

  defp share(c, params \\ %{}) do
    base = %{"name" => "partner", "projects" => [c.p.id], "data_kinds" => ["flags"]}
    {:ok, %{share: s, key: key}} = op(c, "ket_shares.create", Map.merge(base, params))
    {s, key}
  end

  defp hello(c, key, instance \\ Instance.id()),
    do:
      Client.request(:get, c.peer.url, "/api/v1/peering/hello",
        key: key,
        query: %{instance_id: instance, protocol: 1, name: "local", ket_version: "1.0.0"}
      )

  defp flags(c, key, env \\ nil, opts \\ []),
    do:
      Client.request(
        :get,
        c.peer.url,
        "/api/v1/environments/#{env || c.env}/flags",
        [key: key] ++ opts
      )

  # a request with its own headers (the client names this instance and the current protocol)
  defp raw(c, path, key, headers) do
    {status, body} = raw_text(c, path, key, headers)
    {status, Jason.decode!(body)}
  end

  defp raw_text(c, path, key, headers) do
    {:ok, res} =
      Ket.Egress.request(
        "GET",
        c.peer.url <> path,
        [{"authorization", "Bearer " <> key} | headers],
        "",
        timeout: 5_000,
        allow_hosts: ["127.0.0.1"]
      )

    {res.status, res.body}
  end

  # the remote's error as `KetWeb.Problem` sent it
  defp refused({:ok, answer}), do: {:ok, answer}

  defp refused({:error, e}),
    do: {e.details[:remote_code] || to_string(e.code), e.details[:remote_details] || e.details}

  test "the key is shown once and stored hashed; the share lists its prefix", c do
    {s, key} = share(c)
    assert "ket_shr_" <> _ = key
    assert {:ok, %{share: got, allowed_ops: ops}} = op(c, "ket_shares.get", %{"share_id" => s.id})
    assert got.status == "active" and got.peer == nil and got.envs == "*"
    assert got.limits["requests_per_min"] == 600
    assert String.starts_with?(key, got.key.display_prefix)
    refute inspect(got) =~ key
    assert "flags.list" in ops and "events.list" not in ops

    assert {:ok, %{shares: [%{id: id}], next: nil}} = op(c, "ket_shares.list", %{"q" => "PART"})
    assert id == s.id
    # not a key of keys.*: only the shares' admins manage it
    assert {:ok, %{keys: keys}} = op(c, "keys.list")
    refute Enum.any?(keys, &(&1.kind == "shr"))

    assert {:error, %{code: :not_found}} =
             op(c, "keys.revoke", %{"key_id" => got.key.id})

    audit = Repo.one!(from a in Ket.Audit.Entry, where: a.op == "ket_shares.create")
    refute inspect(audit) =~ key
  end

  test "only admins of the org share; a viewer sees nothing of it", c do
    viewer = member(c.org, "member")
    Repo.insert!(%ProjectGrant{project_id: c.p.id, member_id: viewer.id, role: "project_admin"})
    params = %{"name" => "x", "data_kinds" => ["flags"]}
    assert {:error, %{code: :forbidden}} = op(c, "ket_shares.create", params, viewer)
    assert {:error, %{code: :forbidden}} = op(c, "ket_shares.list", %{}, viewer)
    assert {:error, %{code: :forbidden}} = op(c, "peering_requests.list", %{}, viewer)
  end

  test "a share that cannot work is refused with the reason", c do
    create = fn params ->
      {:error, e} = op(c, "ket_shares.create", Map.merge(%{"name" => "x"}, params))
      assert e.code == :invalid_input
      inspect(e)
    end

    assert create.(%{}) =~ "at least one data kind"
    assert create.(%{"data_kinds" => ["flags"], "projects" => ["prj_nope"]}) =~ "not projects"
    assert create.(%{"data_kinds" => ["flags"], "envs" => ["env_nope"]}) =~ "not environments"

    assert create.(%{"data_kinds" => ["flags"], "projects" => [c.p.id], "envs" => [c.env2]}) =~
             "not environments"

    assert create.(%{"data_kinds" => ["flags"], "row_filters" => %{"events" => "true"}}) =~
             "data_kinds"

    assert create.(%{"data_kinds" => ["events"], "row_filters" => %{"events" => "event.name =="}}) =~
             "events:"

    assert create.(%{"data_kinds" => ["flags"], "ip_allow" => ["nope"]}) =~ "ip_allow"

    assert create.(%{"data_kinds" => ["flags"], "expires_at" => "2020-01-01T00:00:00Z"}) =~
             "future"

    assert create.(%{"push" => %{"events" => %{"env_id" => "env_nope"}}}) =~ "outside the share"

    # patterns that allow nothing: a write Op of a read share, an org-level Op, no Op at all
    idle = create.(%{"data_kinds" => ["flags"], "ops" => ["flags.create", "members.*", "nope.x"]})
    assert idle =~ "its mode is read" and idle =~ "never shared" and idle =~ "no Op has this name"
    assert Repo.aggregate(Peering.Share, :count) == 0
  end

  test "hello pins the peer; before it and for another instance nothing answers", c do
    {s, key} = share(c)
    assert {"precondition_failed", %{"reason" => "handshake_required"}} = refused(flags(c, key))

    assert {:ok, h} = hello(c, key)
    assert h["instance_id"] == c.peer.id
    assert %{"peering_protocol" => 1, "api_version" => <<_::binary-4, "-", _::binary>>} = h
    assert h["share"]["data_kinds"] == ["flags"] and h["limits"]["concurrent_queries"] == 4
    assert [%{"slug" => "prod", "project_slug" => "shop"}] = h["environments"]
    assert is_binary(h["analytics_backend"]) and h["row_schemas"] == %{}

    assert {:ok, %{"flags" => [%{"key" => "f1"}]}} = flags(c, key)

    {:ok, %{share: %{peer: pinned}}} = op(c, "ket_shares.get", %{"share_id" => s.id})
    assert pinned.instance_id == Instance.id() and pinned.name == "local"

    # a copied key used by another instance
    assert {:error, %{code: :peer_identity_changed}} = hello(c, key, Ecto.UUID.generate())

    assert {409, %{"code" => "peer_identity_changed"}} =
             raw(c, "/api/v1/environments/#{c.env}/flags", key, [
               {"ket-peer-instance", Ecto.UUID.generate()}
             ])

    # an admin pins it again
    {:ok, %{peer: nil}} =
      op(c, "ket_shares.update", %{"share_id" => s.id, "reset_peer" => true})

    assert {:ok, _} = hello(c, key, "0b7b3f6e-6a3c-4f0e-9b0e-6d5f0a3c2b11")
    assert {:error, %{code: :peer_identity_changed}} = flags(c, key)
  end

  test "scope, mode, destructive Ops, filters and SQL", c do
    {s, key} =
      share(c, %{
        "data_kinds" => ["flags", "cohorts", "events"],
        "mode" => "read_write",
        "ops" => ["flags.*", "cohorts.*", "events.*"]
      })

    {:ok, _} = hello(c, key)
    update = fn params -> op(c, "ket_shares.update", Map.put(params, "share_id", s.id)) end

    post = fn path, body ->
      Client.request(:post, c.peer.url, path, key: key, body: body)
    end

    # another project's environment, and an Op of a kind that is not shared
    assert {"forbidden", %{"reason" => "scope"}} = refused(flags(c, key, c.env2))

    assert {"forbidden", %{"reason" => "data_kinds"}} =
             refused(
               Client.request(:get, c.peer.url, "/api/v1/environments/#{c.env}/issues", key: key)
             )

    # org-level Ops, whatever the patterns
    assert {"forbidden", %{"reason" => "not_shareable"}} =
             refused(Client.request(:get, c.peer.url, "/api/v1/orgs/#{c.org.id}/keys", key: key))

    # a batch passes the same gate
    assert {:ok,
            %{
              "results" => [
                %{"ok" => true},
                %{"ok" => false, "error" => %{"code" => "forbidden"}}
              ]
            }} =
             post.("/api/v1/batch", %{
               ops: [
                 %{name: "flags.list", input: %{env_id: c.env}},
                 %{name: "keys.list", input: %{org_id: c.org.id}}
               ]
             })

    # writes, and the ones that need a confirmation
    assert {:ok, _} =
             post.("/api/v1/projects/#{c.p.id}/flags", %{
               key: "f2",
               name: "f2",
               value_type: "boolean"
             })

    archive = "/api/v1/projects/#{c.p.id}/flags/f2/archive"
    assert {"forbidden", %{"reason" => "allow_destructive"}} = refused(post.(archive, %{}))
    {:ok, _} = update.(%{"allow_destructive" => true})
    assert {:ok, _} = post.(archive, %{})
    {:ok, _} = update.(%{"mode" => "read", "allow_destructive" => false})

    assert {"forbidden", %{"reason" => "mode"}} =
             refused(
               post.("/api/v1/projects/#{c.p.id}/flags", %{
                 key: "f3",
                 name: "f3",
                 value_type: "boolean"
               })
             )

    # SQL names any table: the switch, then every kind with rows
    sql = "/api/v1/environments/#{c.env}/sql"
    assert {"forbidden", %{"reason" => "data_kinds"}} = refused(post.(sql, %{query: "SELECT 1"}))
    all = %{"data_kinds" => Peering.Share.kinds(), "ops" => ["flags.*", "events.*", "sql.query"]}
    {:ok, _} = update.(Map.put(all, "sql", true))
    {:ok, _} = update.(%{"sql" => false})
    assert {"forbidden", %{"reason" => "sql"}} = refused(post.(sql, %{query: "SELECT 1"}))

    # a filtered kind: Ops would show rows the filter hides
    {:ok, _} = update.(%{"row_filters" => %{"events" => "event.name == 'a'"}})

    assert {"forbidden", %{"reason" => "row_filter"}} =
             refused(post.("/api/v1/environments/#{c.env}/events/search", %{}))

    assert {:ok, _} = flags(c, key)

    # only some environments
    {:ok, _} = update.(%{"projects" => "*", "envs" => [c.env2]})
    assert {"forbidden", %{"reason" => "scope"}} = refused(flags(c, key))
    assert {:ok, %{"flags" => []}} = flags(c, key, c.env2)
  end

  test "PII is masked unless the share says raw", c do
    {s, key} = share(c, %{"data_kinds" => ["users"], "ops" => ["users.list"]})
    {:ok, row} = Ket.Keys.authenticate(key, "rest")
    {:ok, get} = Ops.fetch("users.list")
    pinned = %{row | share: %{row.share | peer_instance_id: "x"}}

    assert {:ok, %{scopes: ["users:read"]}} =
             Ops.PeerGate.check(pinned, get, peer: %{instance_id: "x", protocol: 1})

    {:ok, _} = op(c, "ket_shares.update", %{"share_id" => s.id, "pii" => "raw"})
    {:ok, row} = Ket.Keys.authenticate(key, "rest")
    pinned = %{row | share: %{row.share | peer_instance_id: "x"}}

    assert {:ok, %{scopes: ["users:read", "pii:read"], on_behalf_of: "x"} = actor} =
             Ops.PeerGate.check(pinned, get, peer: %{instance_id: "x", protocol: 1})

    # an Op it calls passes with the checked actor, a caller that names no instance does not
    assert {:ok, _} = Ops.PeerGate.check(actor, get, [])
    assert {:error, %{code: :peer_identity_changed}} = Ops.PeerGate.check(pinned, get, [])

    here = %{org_id: c.org.id, project_id: c.p.id, env_id: c.env}
    assert Ket.Authz.can?(actor, "pii:read", here)
    refute Ket.Authz.can?(actor, "pii:read", %{here | project_id: c.p2.id, env_id: c.env2})
    refute Ket.Authz.can?(actor, "projects:admin", here)
  end

  test "expiry and the address list hold per call; revoke ends the key", c do
    soon = DateTime.utc_now() |> DateTime.add(700, :millisecond) |> DateTime.to_iso8601()
    {_, brief} = share(c, %{"name" => "brief", "expires_at" => soon})
    assert {:ok, _} = hello(c, brief)
    assert eventually(fn -> match?({"unauthenticated", _}, refused(hello(c, brief))) end)

    {s, key} = share(c, %{"ip_allow" => ["203.0.113.0/24"]})
    assert {"unauthenticated", _} = refused(hello(c, key))
    {:ok, _} = op(c, "ket_shares.update", %{"share_id" => s.id, "ip_allow" => ["127.0.0.0/8"]})
    assert {:ok, _} = hello(c, key)

    assert {:ok, %{status: "revoked", key: nil}} =
             op(c, "ket_shares.revoke", %{"share_id" => s.id})

    assert {"unauthenticated", _} = refused(flags(c, key))
    assert {:error, %{code: :conflict}} = op(c, "ket_shares.revoke", %{"share_id" => s.id})

    assert {:error, %{code: :conflict}} =
             op(c, "ket_shares.update", %{"share_id" => s.id, "mode" => "read"})

    assert {:ok, %{shares: [%{name: "brief", status: "expired"}]}} = op(c, "ket_shares.list")
    assert {:ok, %{shares: [_, _]}} = op(c, "ket_shares.list", %{"revoked" => true})
  end

  defp eventually(fun, left \\ 100) do
    fun.() or (left > 0 and Process.sleep(20) == :ok and eventually(fun, left - 1))
  end

  test "rotation: one new key, the old one within its grace", c do
    {s, first} = share(c)
    {:ok, _} = hello(c, first)

    rotate = fn grace ->
      op(c, "ket_shares.rotate_key", %{"share_id" => s.id, "grace_s" => grace})
    end

    assert {:ok, %{key: second, share: %{key: %{rotating: true}}}} = rotate.(60)
    assert {:ok, _} = flags(c, first)
    # the same pinned peer
    assert {:ok, _} = flags(c, second)

    # a second rotation ends the first grace; 0 ends the current key now
    assert {:ok, %{key: third, share: %{key: %{rotating: false}}}} = rotate.(0)
    assert {"unauthenticated", _} = refused(flags(c, first))
    assert {"unauthenticated", _} = refused(flags(c, second))
    assert {:ok, _} = flags(c, third)
    assert {:error, %{code: :invalid_input}} = rotate.(31 * 86_400)
  end

  test "every call is audited as the peer and counted", c do
    {s, key} = share(c)
    {:ok, _} = hello(c, key)
    {:ok, _} = flags(c, key)
    {"forbidden", _} = refused(flags(c, key, c.env2))
    # refused calls too: a leaked key that is tried out leaves a trace
    {:error, _} = hello(c, key, Ecto.UUID.generate())

    rows =
      Repo.all(
        from a in Ket.Audit.Entry,
          where: a.actor_kind == "peer",
          order_by: a.inserted_at,
          select: {a.op, a.actor_id, a.on_behalf_of, a.org_id, a.changes}
      )

    me = Instance.id()

    assert [
             {"read:peering.hello", id, ^me, org, _},
             {"read:flags.list", id, ^me, org, _},
             {"read:flags.list", id, ^me, org, scope},
             {"read:peering.hello", id, ^me, org, other}
           ] = rows

    assert {id, org} == {s.id, c.org.id}
    assert scope["refused"] == [nil, "scope"]
    assert other["refused"] == [nil, "peer_identity_changed"]

    Cache.flush_usage()
    assert {:ok, u} = op(c, "ket_shares.usage", %{"share_id" => s.id})
    assert u.total == %{calls: 4, errors: 2}
    assert %{op: "flags.list", calls: 2, errors: 1} = hd(u.ops)
  end

  test "a stream takes the share key and ends with the share", c do
    Application.put_env(:ket, KetWeb.EventsTail, heartbeat_ms: 50)
    on_exit(fn -> Application.delete_env(:ket, KetWeb.EventsTail) end)
    {s, key} = share(c, %{"data_kinds" => ["events"]})
    {:ok, _} = hello(c, key)

    tail =
      Task.async(fn ->
        raw_text(c, "/api/v1/environments/#{c.env}/events/tail", key, [
          {"ket-peer-instance", Instance.id()}
        ])
      end)

    tails = fn ->
      Repo.aggregate(from(a in Ket.Audit.Entry, where: a.op == "read:events.tail"), :count)
    end

    # connected and checked again at least once
    assert eventually(fn -> tails.() > 1 end)
    {:ok, _} = op(c, "ket_shares.revoke", %{"share_id" => s.id})
    assert {200, body} = Task.await(tail)
    assert body =~ ": ping" and body =~ "event: error" and body =~ "unauthenticated"
  end

  test "protocol and schema negotiation", c do
    {_, key} = share(c, %{"data_kinds" => ["flags"], "ops" => ["flags.evaluate", "flags.list"]})
    {:ok, _} = hello(c, key)

    assert {:ok, %{"ops" => ops, "ops_hash" => hash, "next" => nil}} =
             Client.request(:get, c.peer.url, "/api/v1/peering/ops", key: key)

    assert Enum.map(ops, & &1["name"]) == ["flags.evaluate", "flags.list"]
    assert {:ok, %{"ops_hash" => ^hash}} = hello(c, key)

    {:ok, op} = Ops.fetch("flags.evaluate")
    spec = Enum.find(ops, &(&1["name"] == "flags.evaluate"))
    assert spec["schema_hash"] == PeerSchemas.hash(op)
    assert spec["input_schema"]["additionalProperties"] == false

    call = fn body, schema ->
      Client.request(:post, c.peer.url, "/api/v1/environments/#{c.env}/flags/evaluate",
        key: key,
        body: body,
        op_schema: schema
      )
    end

    # another schema is fine while the input fits ours
    assert {:ok, _} = call.(%{context: %{}}, "0123")
    bad = %{context: 5, gone: true}
    assert {:error, %{code: :invalid_input, details: d}} = call.(bad, "0123")
    assert d.reason == "peer_schema_mismatch"
    assert d["schema_hash"] == PeerSchemas.hash(op)
    assert Enum.any?(d["fields"], &(&1 =~ "gone")) or Enum.any?(d["fields"], &(&1 =~ "context"))
    # with the schema we have it is the caller's mistake
    assert {:error, %{details: d}} = call.(bad, PeerSchemas.hash(op))
    refute d[:reason] == "peer_schema_mismatch"
  end

  test "an older protocol gets 426 with the oldest one served", c do
    {_, key} = share(c)

    path = "/api/v1/peering/hello?protocol=1&instance_id=#{Instance.id()}"
    assert {426, body} = raw(c, path, key, [{"ket-peering-protocol", "0"}])
    assert %{"code" => "peer_upgrade_required", "details" => %{"min_protocol" => 1}} = body
  end

  test "the share's own rate and concurrency", c do
    {_, key} = share(c, %{"limits" => %{"requests_per_min" => 60, "concurrent_queries" => 1}})
    assert {:ok, _} = hello(c, key)
    # 60 a minute: one a second, six at once
    results = for _ <- 1..12, do: flags(c, key)
    assert {:error, %{code: :rate_limited, details: %{retry_after: _}}} = List.last(results)

    {:ok, actor} = Ket.Keys.authenticate(key, "rest")
    me = self()

    task =
      Task.async(fn ->
        Peering.slot(actor.share, fn ->
          send(me, :in)
          receive do: (:go -> :done)
        end)
      end)

    assert_receive :in
    assert {:error, %{code: :rate_limited}} = Peering.slot(actor.share, fn -> :ran end)
    send(task.pid, :go)
    assert Task.await(task) == :done
    # nested calls stay in their slot
    assert Peering.slot(actor.share, fn -> Peering.slot(actor.share, fn -> :ran end) end) == :ran
  end

  test "the peering endpoints take share keys and nothing else", c do
    {:ok, sat, _} =
      Ket.Keys.issue(%{
        kind: :sk,
        org_id: c.org.id,
        env_id: c.env,
        name: "sk",
        scopes: ["all"]
      })

    assert {"forbidden", _} = refused(hello(c, sat))
    assert {:error, %{code: :forbidden}} = Ops.run("peering.ops", c.admin, %{})
    {_, key} = share(c)
    assert Ket.Keys.authenticate(key, "mcp") == :error
    assert Ket.Keys.authenticate(key, "git") == :error
  end
end
