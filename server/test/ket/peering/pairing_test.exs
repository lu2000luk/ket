defmodule Ket.Peering.PairingTest do
  # Pairing by code and the local side's handshake (21 §8.3-§8.4, #411): both instances in one test through
  # `Ket.Test.PeerInstance`. Shares the instance settings and Oban: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Config, Integrations, Ops, Peering, Tenancy}
  alias Ket.Ingest.RateLimit
  alias Ket.Peering.{Client, Instance, Pairing, Peer, Peers, Request, Seal, Shares}
  alias Ket.Peering.Jobs.{Pair, Sweep}
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}
  alias Ket.Test.PeerInstance

  setup do
    :ets.delete_all_objects(RateLimit.table())
    boot = Application.get_env(:ket, :boot, [])
    on_exit(fn -> Application.put_env(:ket, :boot, boot) end)
    boot(public_url: "https://local.example.com")
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    # the remote org and the local one
    remote = org("remote")
    local = org("local")
    Instance.forget()
    peer = PeerInstance.start()
    on_exit(fn -> PeerInstance.stop(peer) end)
    %{remote: remote, local: local, peer: peer}
  end

  defp boot(kv),
    do:
      Application.put_env(
        :ket,
        :boot,
        Keyword.merge(Application.get_env(:ket, :boot, []), kv)
      )

  defp org(slug) do
    {:ok, org} = Tenancy.create_org(%{slug: slug, name: slug})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "shop", name: "Shop"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: p.id, slug: "prod", name: "P", kind: :production})

    mem = Repo.insert!(%Member{email: "a#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: mem.id, role: "owner"})
    Repo.insert!(%ProjectGrant{project_id: p.id, member_id: mem.id, role: "project_admin"})
    actor = %Actor{kind: :member, id: mem.id, org_id: org.id, request_id: "req-1"}
    %{org: org.id, p: p.id, env: env.id, actor: actor}
  end

  # the remote admin, and the local one
  defp there(c, name, params \\ %{}),
    do: Ops.run(name, c.remote.actor, Map.put(params, "org_id", c.remote.org))

  defp here(c, name, params),
    do: Ops.run(name, c.local.actor, Map.put(params, "env_id", c.local.env))

  @scope %{"projects" => ["shop"], "envs" => ["prod"], "data_kinds" => ["events", "flags"]}

  defp pair(c, scope \\ @scope, name \\ "partner"),
    do:
      here(c, "ket_peers.pair", %{
        "remote_url" => c.peer.url <> "/",
        "name" => name,
        "requested" => scope
      })

  defp poll(id), do: Pair.perform(%Oban.Job{args: %{"id" => id}})
  defp open(c, mode), do: {:ok, _} = there(c, "peering_settings.update", %{"requests" => mode})

  defp connected(c) do
    open(c, "on")
    {:ok, %{id: id}} = pair(c)
    {:ok, %{share: share}} = there(c, "peering_requests.approve", %{"request_id" => id})
    :ok = poll(id)
    {:ok, i} = Integrations.get(target(c), "partner")
    {i, share}
  end

  defp target(c), do: %{org_id: c.local.org, project_id: c.local.p, env_id: c.local.env}

  describe "the door" do
    test "is closed by default, opens for a window or for good", c do
      assert {:ok, %{requests: "off", instance_id: _}} = there(c, "peering_settings.get")
      assert {:error, e} = pair(c)
      assert e.code == :upstream_error and e.details.remote_code == "forbidden"
      assert e.details.remote_details["reason"] == "requests_off"
      assert Repo.aggregate(Request, :count) == 0

      assert {:ok, %{requests: "window", window_until: until}} =
               there(c, "peering_settings.update", %{"requests" => "window"})

      assert_in_delta DateTime.diff(until, DateTime.utc_now()), 1800, 5
      assert {:ok, %{status: "pending"}} = pair(c)

      # the window ends by itself
      Repo.update_all(from(s in "instance_settings", where: s.key == "peering_window_until"),
        set: [value: "2020-01-01T00:00:00Z"]
      )

      assert {:ok, %{requests: "off"}} = there(c, "peering_settings.get")
      open(c, "on")

      assert Config.Instance.view()
             |> Enum.find(&(&1.key == "peering_requests"))
             |> Map.get(:value)

      open(c, "off")
      assert {:error, _} = pair(c)
    end

    test "only an instance admin opens it, only a shares admin sees who asked", c do
      open(c, "on")
      {:ok, %{id: id}} = pair(c)
      Repo.update_all(Membership, set: [role: "member"])

      for {op, params} <- [
            {"peering_settings.update", %{"requests" => "on"}},
            {"peering_requests.list", %{}},
            {"peering_requests.get", %{"request_id" => id}},
            {"peering_requests.approve", %{"request_id" => id}},
            {"peering_requests.reject", %{"request_id" => id}}
          ],
          do: assert({:error, %{code: :forbidden}} = there(c, op, params), op)
    end

    test "limits per address and pending in total; bad requests are refused", c do
      open(c, "on")
      boot(peering_requests_per_hour: 2)
      assert {:ok, _} = pair(c, @scope, "a")
      assert {:ok, _} = pair(c, @scope, "b")
      assert {:error, %{code: :rate_limited}} = pair(c, @scope, "c")

      boot(peering_requests_per_hour: 100, peering_max_pending: 2)
      assert {:error, %{code: :rate_limited}} = pair(c, @scope, "c")
      boot(peering_max_pending: 50)

      {public, _} = Seal.keypair()

      post = fn over ->
        Client.request(:post, c.peer.url, "/api/v1/peering/requests",
          body:
            Map.merge(
              %{
                instance_id: Ecto.UUID.generate(),
                name: "x",
                url: "https://x.example",
                public_key: Base.encode64(public),
                requested: %{data_kinds: ["flags"]}
              },
              over
            )
        )
      end

      assert {:ok, %{"code" => "KET-" <> _}} = post.(%{})

      for bad <- [
            %{public_key: "AAAA"},
            %{url: "javascript:alert(1)"},
            %{url: "https://user:pw@x.example"},
            %{requested: %{data_kinds: ["secrets"]}},
            %{requested: %{}},
            %{instance_id: "x y"}
          ],
          do: assert({:error, %{code: :invalid_input}} = post.(bad), inspect(bad))

      assert {:error, %{code: :peer_upgrade_required, details: %{"min_protocol" => 1}}} =
               post.(%{protocol: 0})

      assert List.last(PeerInstance.calls(c.peer)).status == 426
    end
  end

  describe "pairing by code" do
    test "approve, narrowed: the integration appears here with the sealed key", c do
      open(c, "on")
      assert {:ok, p} = pair(c)
      assert p.status == "pending" and p.code =~ ~r/\AKET-....-....-....\z/
      assert p.remote.instance_id == c.peer.id
      assert_enqueued_pair(p.id)
      assert {:snooze, 5} = poll(p.id)

      assert {:ok, %{pairings: [^p], next: nil}} =
               here(c, "ket_peers.pairings", %{"pending" => true})

      # nothing secret in the row or the answer
      row = Repo.get!(Pairing, p.id)
      refute inspect(row) =~ "secrets_enc"
      refute row.secrets_enc =~ "private"

      # the remote admin finds it by the code the other one reads out
      typed = p.code |> String.downcase() |> String.replace("-", " ")

      assert {:ok, %{requests: [r]}} = there(c, "peering_requests.list", %{"code" => typed})
      assert r.id == p.id and r.code == p.code and r.requester.url == "https://local.example.com"

      assert {:ok, %{requests: []}} =
               there(c, "peering_requests.list", %{"code" => "KET-0000-0000-0000"})

      assert {:ok, %{in_org: in_org}} =
               there(c, "peering_requests.get", %{"request_id" => p.id})

      assert in_org == %{projects: [c.remote.p], envs: [c.remote.env], unknown: []}

      approve = fn params ->
        there(c, "peering_requests.approve", Map.put(params, "request_id", p.id))
      end

      # never wider than asked
      for {wide, field} <- [
            {%{"projects" => "*"}, :projects},
            {%{"data_kinds" => ["users"]}, :data_kinds},
            {%{"mode" => "read_write"}, :mode},
            {%{"push" => %{"events" => %{"env_id" => c.remote.env}}}, :push}
          ] do
        assert {:error, %{code: :invalid_input, details: %{fields: [^field]}}} = approve.(wide)
      end

      for wrong <- ["KET-0000-0000-0000", "0000", "KET"] do
        assert {:error, %{code: :invalid_input}} = approve.(%{"code" => wrong}), wrong
      end

      # the end of the code is enough, with a letter O typed for a zero
      typed = p.code |> String.slice(-4, 4) |> String.downcase() |> String.replace("0", "o")

      assert {:ok, %{request: r, share: s}} =
               approve.(%{"data_kinds" => ["flags"], "ops" => ["flags.list"], "code" => typed})

      assert r.status == "approved" and r.share_id == s.id
      assert s.name == "local.example.com" and s.data_kinds == ["flags"] and s.pii == "masked"
      assert {:error, %{code: :conflict}} = approve.(%{})

      assert :ok = poll(p.id)

      assert {:ok, %{status: "connected", integration_id: int, error: nil}} =
               here(c, "ket_peers.pair_status", %{"pairing_id" => p.id})

      assert {:ok, %{pairings: []}} = here(c, "ket_peers.pairings", %{"pending" => true})
      assert {:ok, %{pairings: [%{id: _}]}} = here(c, "ket_peers.pairings", %{})

      {:ok, i} = Integrations.get(target(c), "partner")
      assert i.id == int and i.kind == "ket"

      assert {:ok, %{credentials: %{"share_key" => "ket_shr_" <> _ = key}}} =
               Integrations.resolved(i, c.local.env)

      assert {:ok, %{share_id: _}} = {:ok, %{share_id: share_of(key)}}

      # the handshake ran: both sides pinned, the sealed key and the local secrets are gone
      assert Repo.get!(Pairing, p.id).secrets_enc == nil
      assert %{status: :claimed, sealed: nil} = Repo.get!(Request, p.id)
      assert %Peer{error: nil, kinds_unsupported: []} = peer = Peers.get(i.id)
      assert peer.instance_id == c.peer.id
      assert {:ok, share} = Shares.get(c.remote.org, s.id)
      assert share.peer_instance_id == Instance.id()

      assert {:ok, %{ops: [%{"name" => "flags.list"} = op], peer: %{error: nil}}} =
               here(c, "ket_peers.ops", %{"integration" => "partner"})

      refute is_map_key(op, "input_schema")

      assert {:ok, %{ops: [%{"input_schema" => %{}}]}} =
               here(c, "ket_peers.ops", %{"integration" => "partner", "schemas" => true})

      # polling again does nothing
      assert :ok = poll(p.id)
      logs = Repo.all(from a in Ket.Audit.Entry, select: a.changes)
      refute inspect(logs) =~ key
    end

    defp share_of(key) do
      {:ok, actor} = Ket.Keys.authenticate(key, "rest")
      actor.id
    end

    defp assert_enqueued_pair(id) do
      assert [%{args: %{"id" => ^id}}] =
               Repo.all(from j in Oban.Job, where: j.worker == "Ket.Peering.Jobs.Pair")
    end

    test "the pairing is connected before the handshake: a crash there loses nothing", c do
      open(c, "on")
      {:ok, p} = pair(c)
      {:ok, _} = there(c, "peering_requests.approve", %{"request_id" => p.id})
      me = self()

      PeerInstance.patch(c.peer, fn
        %{"peering_protocol" => _} ->
          send(me, {:at_hello, Repo.get!(Pairing, p.id)})
          %{"not" => "a Ket"}

        other ->
          other
      end)

      assert :ok = poll(p.id)
      assert_received {:at_hello, %{status: :connected, integration_id: "int_" <> _, error: nil}}

      # the health check goes on from there
      PeerInstance.patch(c.peer, nil)
      {:ok, i} = Integrations.get(target(c), "partner")
      assert Peers.get(i.id).error_code == "upstream_error"
      assert :ok = Peering.Kind.health(resolved(i, c), [])
      assert Peers.get(i.id).instance_id == c.peer.id
    end

    test "a name taken since the request does not lose the key", c do
      open(c, "on")
      {:ok, p} = pair(c)
      {:ok, _} = there(c, "peering_requests.approve", %{"request_id" => p.id})

      {:ok, _, _} =
        Integrations.create(
          target(c),
          %{
            kind: "ket",
            name: "partner",
            config: %{"url" => c.peer.url},
            credentials: %{"share_key" => "ket_shr_other"}
          },
          c.local.actor.id
        )

      assert :ok = poll(p.id)
      assert %{status: :connected, integration_id: id} = Repo.get!(Pairing, p.id)
      assert Repo.get!(Integrations.Integration, id).name =~ ~r/\Apartner-.{6}\z/
    end

    test "Op patterns are compared by the Ops they allow", c do
      open(c, "on")
      {:ok, p} = pair(c, Map.put(@scope, "ops", ["flags.get", "flags.get_*", "flags.list"]))
      approve = &there(c, "peering_requests.approve", %{"request_id" => p.id, "ops" => &1})

      # wider by a pattern, or by falling back to every read Op
      assert {:error, %{details: %{fields: [:ops]}}} = approve.(["flags.*"])
      assert {:error, %{details: %{fields: [:ops]}}} = approve.(nil)
      assert {:error, %{details: %{reason: "idle_patterns"}}} = approve.(["users.list"])
      assert {:ok, %{share: %{ops: ["flags.g*"]}}} = approve.(["flags.g*"])
    end

    test "an existing name is refused before anybody is asked", c do
      open(c, "on")
      connected(c)
      n = Repo.aggregate(Request, :count)
      assert {:error, %{code: :conflict}} = pair(c)
      assert Repo.aggregate(Request, :count) == n
    end

    test "reject: the requester sees why", c do
      open(c, "on")
      {:ok, p} = pair(c)
      params = %{"request_id" => p.id, "reason" => "ask for less"}
      assert {:ok, %{status: "rejected"}} = there(c, "peering_requests.reject", params)
      assert {:error, %{code: :conflict}} = there(c, "peering_requests.reject", params)
      assert :ok = poll(p.id)

      assert {:ok, %{status: "rejected", error: "ask for less", integration_id: nil}} =
               here(c, "ket_peers.pair_status", %{"pairing_id" => p.id})
    end

    test "a day without an answer ends it on both sides; a late key is revoked", c do
      open(c, "on")
      {:ok, p} = pair(c)
      {:ok, late} = pair(c, @scope, "late")
      {:ok, %{share: s}} = there(c, "peering_requests.approve", %{"request_id" => late.id})
      past = DateTime.add(DateTime.utc_now(), -1, :second)
      Repo.update_all(Request, set: [expires_at: past])

      assert {:error, %{code: :conflict}} =
               there(c, "peering_requests.approve", %{"request_id" => p.id})

      assert :ok = poll(p.id)
      assert %{status: :expired, secrets_enc: nil} = Repo.get!(Pairing, p.id)

      assert :ok = Sweep.perform(%Oban.Job{})
      assert Repo.get!(Request, late.id).sealed == nil
      assert {:ok, %{revoked_at: %DateTime{}}} = Shares.get(c.remote.org, s.id)

      # the local clock ends it too when the other side is gone
      Repo.update_all(from(x in Pairing, where: x.id == ^late.id), set: [expires_at: past])
      assert :ok = poll(late.id)
      assert Repo.get!(Pairing, late.id).status == :expired
    end

    test "only the poll secret opens the status, and it never leaves the header", c do
      open(c, "on")
      {:ok, p} = pair(c)
      path = "/api/v1/peering/requests/#{p.id}"

      for headers <- [[], [{"ket-poll-secret", "wrong"}]] do
        assert {:error, e} = Client.request(:get, c.peer.url, path, headers: headers)
        assert e.details.remote_status == 404
      end

      assert {:snooze, _} = poll(p.id)
      polled = List.last(PeerInstance.calls(c.peer))
      assert {_, secret} = List.keyfind(polled.headers, "ket-poll-secret", 0)
      refute polled.path =~ secret
      # as a query parameter it does not count
      assert {:error, _} =
               Client.request(:get, c.peer.url, path, query: %{poll_secret: secret})
    end

    test "an unreachable instance is asked again", c do
      open(c, "on")
      {:ok, p} = pair(c)
      Repo.update_all(Pairing, set: [remote_url: "http://127.0.0.1:9"])
      assert {:snooze, 5} = poll(p.id)

      assert {:ok, %{status: "pending", error: "the other Ket" <> _}} =
               here(c, "ket_peers.pair_status", %{"pairing_id" => p.id})
    end

    test "a changed code means somebody sits between the two", c do
      open(c, "on")
      PeerInstance.patch(c.peer, &Map.replace(&1, "code", "KET-0000-0000-0000"))
      assert {:error, %{details: %{reason: "code_mismatch"}}} = pair(c)
      assert Repo.aggregate(Pairing, :count) == 0
    end
  end

  describe "the handshake" do
    test "another instance at the address is refused until an admin confirms", c do
      {i, share} = connected(c)
      new = Ecto.UUID.generate()
      PeerInstance.become(c.peer, new)
      params = %{"integration" => "partner"}

      assert {:error, %{code: :peer_identity_changed}} = here(c, "ket_peers.handshake", params)
      # kept although the Op failed
      assert %Peer{seen_instance_id: ^new, error_code: "peer_identity_changed"} = Peers.get(i.id)
      assert Peers.get(i.id).instance_id == c.peer.id
      assert {:error, _} = Peering.Kind.health(resolved(i, c), [])

      # a third one answers by the time the admin confirms: only the id they saw is pinned
      third = Ecto.UUID.generate()
      PeerInstance.become(c.peer, third)
      confirm = Map.put(params, "confirm_instance_id", new)

      assert {:error, %{code: :peer_identity_changed, details: %{seen_instance_id: ^third}}} =
               here(c, "ket_peers.handshake", confirm)

      PeerInstance.become(c.peer, new)

      assert {:ok, %{instance_id: ^new, seen_instance_id: nil, error: nil}} =
               here(c, "ket_peers.handshake", confirm)

      # the other direction: the remote pinned this instance
      Repo.update_all(from(s in Peering.Share, where: s.id == ^share.id),
        set: [peer_instance_id: "another-instance"]
      )

      assert {:error, %{code: :peer_identity_changed}} = here(c, "ket_peers.handshake", params)
    end

    defp resolved(i, c) do
      {:ok, inst} = Integrations.resolved(i, c.local.env)
      inst
    end

    test "health repeats it when due and reports a newer row format", c do
      {i, _} = connected(c)

      hellos = fn ->
        Enum.count(PeerInstance.calls(c.peer), &(&1.path == "/api/v1/peering/hello"))
      end

      n = hellos.()
      assert :ok = Peering.Kind.health(resolved(i, c), [])
      assert hellos.() == n

      old = DateTime.add(DateTime.utc_now(), -3601, :second)
      Repo.update_all(Peer, set: [last_handshake_at: old])
      ops_calls = fn -> Enum.count(PeerInstance.calls(c.peer), &(&1.path =~ "peering/ops")) end
      m = ops_calls.()
      assert :ok = Peering.Kind.health(resolved(i, c), [])
      assert hellos.() == n + 1
      # unchanged Ops are not read again
      assert ops_calls.() == m

      PeerInstance.patch(c.peer, fn
        %{"row_schemas" => rows} = h -> %{h | "row_schemas" => Map.put(rows, "events", "2.0")}
        other -> other
      end)

      Repo.update_all(Peer, set: [last_handshake_at: old])
      assert {:degraded, msg} = Peering.Kind.health(resolved(i, c), [])
      assert msg =~ "events"
      # known until the next handshake, without another call
      assert {:degraded, _} = Peering.Kind.health(resolved(i, c), [])
    end

    test "a peer cannot fill the memory or the database", c do
      {i, _} = connected(c)
      params = %{"integration" => "partner"}
      cursor = Base.url_encode64(~s(["a"]), padding: false)

      PeerInstance.patch(c.peer, fn
        # pages without an end, each within the limit
        %{"ops" => _} = page ->
          Map.merge(page, %{"pad" => String.duplicate("x", 700_000), "next" => cursor})

        hello ->
          Map.put(hello, "junk", String.duplicate("x", 1000))
      end)

      boot(peering_max_answer_mb: 1)
      n = length(PeerInstance.calls(c.peer))
      assert {:error, e} = here(c, "ket_peers.handshake", params)
      assert e.details.reason == "too_large" and e.message =~ "KET_PEERING_MAX_ANSWER_MB"
      assert length(PeerInstance.calls(c.peer)) == n + 3

      PeerInstance.patch(c.peer, &Map.put(&1, "junk", String.duplicate("x", 1000)))
      assert {:ok, _} = here(c, "ket_peers.handshake", params)
      refute is_map_key(Peers.get(i.id).hello, "junk")

      boot(peering_max_hello_kb: 1)
      assert {:error, %{message: msg}} = here(c, "ket_peers.handshake", params)
      assert msg =~ "KET_PEERING_MAX_HELLO_KB"
    end

    test "a peer that is too old or no Ket says so", c do
      {_, _} = connected(c)
      params = %{"integration" => "partner"}
      PeerInstance.patch(c.peer, &Map.replace(&1, "peering_protocol", 0))
      assert {:error, %{code: :peer_upgrade_required}} = here(c, "ket_peers.handshake", params)
      PeerInstance.patch(c.peer, fn _ -> %{"ok" => true} end)
      assert {:error, %{code: :upstream_error}} = here(c, "ket_peers.handshake", params)
      PeerInstance.patch(c.peer, nil)
      assert {:ok, %{error: nil}} = here(c, "ket_peers.handshake", params)
    end

    test "an edited share shows after the next handshake; a revoked one is an error", c do
      {i, share} = connected(c)
      params = %{"integration" => "partner"}
      ids = %{"share_id" => share.id}

      {:ok, _} = there(c, "ket_shares.update", Map.put(ids, "data_kinds", ["events"]))
      assert {:ok, peer} = here(c, "ket_peers.handshake", params)
      assert peer.share["data_kinds"] == ["events"]
      assert {:ok, %{ops: ops}} = here(c, "ket_peers.ops", params)
      refute Enum.any?(ops, &(&1["name"] == "flags.list"))

      {:ok, _} = there(c, "ket_shares.revoke", ids)
      assert {:error, e} = here(c, "ket_peers.handshake", params)
      assert e.code == :upstream_error and e.details.remote_code == "unauthenticated"
      assert Peers.get(i.id).error =~ "unauthenticated"
    end

    test "a pasted share key works the same way", c do
      {:ok, %{key: key}} =
        there(c, "ket_shares.create", %{"name" => "pasted", "data_kinds" => ["flags"]})

      base = %{"org_id" => c.local.org, "env_id" => c.local.env}

      create = fn url ->
        Ops.run(
          "integrations.create",
          c.local.actor,
          Map.merge(base, %{
            "kind" => "ket",
            "name" => "pasted",
            "config" => %{"url" => url},
            "credentials" => %{"share_key" => key}
          })
        )
      end

      assert {:error, _} = create.("https://user:pw@x.example")

      assert {:ok, %{provides: ["ket_peer", "otel_federated", "telemetry_sink"]}} =
               create.(c.peer.url)

      assert {:ok, %{ok: true, details: details}} =
               Ops.run("integrations.test", c.local.actor, Map.put(base, "id", "pasted"))

      assert details["name"] == Instance.name()

      assert {:ok, %{peering_protocol: 1}} =
               here(c, "ket_peers.handshake", %{"integration" => "pasted"})

      assert {:error, %{code: :not_found}} =
               here(c, "ket_peers.handshake", %{"integration" => "nope"})
    end
  end

  test "the sweep removes what is over", c do
    open(c, "on")
    {i, _} = connected(c)
    old = DateTime.add(DateTime.utc_now(), -100 * 86_400, :second)
    Repo.update_all(Request, set: [updated_at: old])
    Repo.update_all(Pairing, set: [updated_at: old])

    Repo.update_all(from(x in Integrations.Integration, where: x.id == ^i.id),
      set: [deleted_at: old]
    )

    assert :ok = Sweep.perform(%Oban.Job{})

    for t <- [Request, Pairing, Peer, Peering.PeerSchema],
        do: assert(Repo.aggregate(t, :count) == 0)
  end
end
