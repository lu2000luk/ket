defmodule Ket.AuditSinksTest do
  # 06 §5.9 audit streaming against protocol-level fakes: a signed webhook (Bandit), an S3-compatible bucket
  # (SigV4 recomputed by the fake), syslog over TCP (octet counting) and UDP; the audit_sinks Ops.
  use Ket.RepoCase, async: false
  # failed deliveries are logged
  @moduletag :capture_log

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Audit.{Checkpoint, Entry, Sinks}
  alias Ket.Tenancy.{Member, Membership}
  alias Ket.Vault.KMS

  defmodule Fake do
    @moduledoc false
    @behaviour Plug
    import Plug.Conn

    def init(o), do: o

    def call(conn, _) do
      {:ok, body, conn} = read_body(conn, length: 10_000_000)
      headers = Map.new(conn.req_headers)

      Agent.update(
        :sink_fake,
        &(&1 ++
            [
              %{
                method: conn.method,
                path: conn.request_path,
                headers: headers,
                body: body,
                port: conn.port
              }
            ])
      )

      send_resp(conn, Agent.get(:sink_status, & &1), "")
    end
  end

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, other} = Tenancy.create_org(%{slug: "other", name: "Other"})

    start_supervised!(%{
      id: :sink_fake,
      start: {Agent, :start_link, [fn -> [] end, [name: :sink_fake]]}
    })

    start_supervised!(%{
      id: :sink_status,
      start: {Agent, :start_link, [fn -> 200 end, [name: :sink_status]]}
    })

    bandit = start_supervised!({Bandit, plug: Fake, port: 0, ip: :loopback, startup_log: false})
    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)

    m = Repo.insert!(%Member{email: "o@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: "owner"})
    owner = %Actor{kind: :member, id: m.id, org_id: org.id, request_id: "req-1"}

    for {o, at} <- [
          {org, ~U[2026-03-01 10:05:00.000000Z]},
          {org, ~U[2026-03-01 10:06:00.000000Z]},
          {org, ~U[2026-03-01 11:01:00.000000Z]},
          {other, ~U[2026-03-01 10:00:00.000000Z]}
        ],
        do: entry(o.id, at)

    %{org: org, port: port, owner: owner}
  end

  defp entry(org_id, at) do
    Repo.insert!(%Entry{
      org_id: org_id,
      actor_kind: "member",
      actor_id: "mem_x",
      op: "flags.update",
      resource_type: "flags",
      changes: %{"enabled" => [false, true]},
      inserted_at: at
    })
  end

  defp calls, do: Agent.get(:sink_fake, & &1)
  defp reset, do: Agent.update(:sink_fake, fn _ -> [] end)

  test "webhook: signed batches in order, once; failures kept; the Ops", c do
    secret = "0123456789abcdef-signing"

    assert {:ok, %{id: id, has_secret: true, kind: "webhook"} = out} =
             Ops.run("audit_sinks.create", c.owner, %{
               "org_id" => c.org.id,
               "name" => "SIEM",
               "kind" => "webhook",
               "config" => %{"url" => "http://127.0.0.1:#{c.port}/hook"},
               "secret" => secret,
               "backfill" => true,
               "publish_checkpoints" => true
             })

    refute Map.has_key?(out, :secret)
    [created] = Repo.all(from e in Entry, where: e.op == "audit_sinks.create")
    assert created.changes["secret"] == "[redacted]"

    {:ok, sink} = Sinks.get(c.org.id, id)
    assert {:ok, 3} = Sinks.deliver(sink)

    [%{method: "POST", path: "/hook", headers: h, body: body}] = calls()
    assert %{"type" => "audit.entries", "entries" => es} = Jason.decode!(body)

    assert Enum.map(es, & &1["inserted_at"]) ==
             ~w(2026-03-01T10:05:00.000000Z 2026-03-01T10:06:00.000000Z 2026-03-01T11:01:00.000000Z)

    # entries are their canonical JSON, byte for byte
    first = Repo.one!(from e in Entry, where: e.inserted_at == ^~U[2026-03-01 10:05:00.000000Z])
    assert body =~ Checkpoint.canonical(first)

    mac =
      :crypto.mac(:hmac, :sha256, secret, "#{h["webhook-id"]}.#{h["webhook-timestamp"]}.#{body}")

    assert h["webhook-signature"] == "v1," <> Base.encode64(mac)

    # nothing new: nothing sent (the create Op's own row is younger than the 60 s lag)
    reset()
    {:ok, sink} = Sinks.get(c.org.id, id)
    assert {:ok, 0} = Sinks.deliver(sink)
    assert calls() == []

    # a failing receiver keeps the cursor and records the error; the next run sends the entry
    entry(c.org.id, ~U[2026-03-01 12:00:00.000000Z])
    Agent.update(:sink_status, fn _ -> 500 end)
    assert %{^id => {:error, "HTTP 500"}} = Sinks.deliver_all()

    assert {:ok, %{failures: 1, last_error: "HTTP 500", delivered_count: 3}} =
             Ops.run("audit_sinks.get", c.owner, %{"org_id" => c.org.id, "id" => id})

    Agent.update(:sink_status, fn _ -> 204 end)
    reset()
    assert %{^id => {:ok, 1}} = Sinks.deliver_all()
    assert [%{body: b}] = calls()
    assert [%{"inserted_at" => "2026-03-01T12:00:00.000000Z"}] = Jason.decode!(b)["entries"]

    # checkpoints are published to sinks that asked for them; a failed publish is kept and retried
    [_cp] = Checkpoint.run(c.org.id, ~D[2026-03-01])
    Agent.update(:sink_status, fn _ -> 503 end)
    assert %{^id => {:error, "checkpoint 2026-03-01: HTTP 503"}} = Sinks.deliver_all()
    assert {:ok, %{last_error: "checkpoint 2026-03-01: HTTP 503"}} = Sinks.get(c.org.id, id)

    Agent.update(:sink_status, fn _ -> 204 end)
    reset()
    assert %{^id => {:ok, 0}} = Sinks.deliver_all()
    assert [%{body: b}] = calls()

    assert %{
             "type" => "audit.checkpoint",
             "checkpoint" => %{"day" => "2026-03-01", "entry_count" => 4}
           } = Jason.decode!(b)

    # published once
    reset()
    assert %{^id => {:ok, 0}} = Sinks.deliver_all()
    assert calls() == []

    reset()

    assert {:ok, %{ok: true, error: nil}} =
             Ops.run("audit_sinks.test", c.owner, %{"org_id" => c.org.id, "id" => id})

    assert [%{body: b}] = calls()
    assert %{"type" => "audit.test"} = Jason.decode!(b)

    assert {:ok, %{sinks: [%{id: ^id}], next: nil}} =
             Ops.run("audit_sinks.list", c.owner, %{"org_id" => c.org.id})

    assert {:ok, %{enabled: false}} =
             Ops.run("audit_sinks.update", c.owner, %{
               "org_id" => c.org.id,
               "id" => id,
               "enabled" => false
             })

    assert Sinks.deliver_all() == %{}

    assert {:error, %{code: :invalid_input}} =
             Ops.run("audit_sinks.update", c.owner, %{
               "org_id" => c.org.id,
               "id" => id,
               "config" => %{"url" => "ftp://x"}
             })

    assert {:ok, _} = Ops.run("audit_sinks.delete", c.owner, %{"org_id" => c.org.id, "id" => id})

    assert {:error, %{code: :not_found}} =
             Ops.run("audit_sinks.get", c.owner, %{"org_id" => c.org.id, "id" => id})

    assert {:error, %{code: :invalid_input}} =
             Ops.run("audit_sinks.create", c.owner, %{
               "org_id" => c.org.id,
               "name" => "x",
               "kind" => "webhook",
               "config" => %{"url" => "http://127.0.0.1/"}
             })
  end

  test "s3: one SigV4-signed JSONL object per hour", c do
    {:ok, sink} =
      Sinks.create(c.org.id, %{
        name: "archive",
        kind: "s3",
        config: %{
          "url" => "http://127.0.0.1:#{c.port}/bucket",
          "prefix" => "audit/ket",
          "region" => "eu-west-1",
          "access_key_id" => "AKID"
        },
        secret: "SECRETSECRETSECRET",
        backfill: true
      })

    assert {:ok, 3} = Sinks.deliver(sink)
    [ten, eleven] = calls()
    assert ten.method == "PUT"
    assert ten.path =~ ~r{^/bucket/audit/ket/#{c.org.id}/2026/03/01/10-aud_[a-z0-9]+\.jsonl$}
    assert eleven.path =~ ~r{/2026/03/01/11-aud_}
    assert ten.body |> String.split("\n", trim: true) |> length() == 2

    # the fake recomputes the signature from what arrived
    for call <- [ten, eleven] do
      url = "http://127.0.0.1:#{call.port}#{call.path}"

      {:ok, naive} =
        NaiveDateTime.from_iso8601(
          String.replace(
            call.headers["x-amz-date"],
            ~r/(\d{4})(\d\d)(\d\d)T(\d\d)(\d\d)(\d\d)Z/,
            "\\1-\\2-\\3T\\4:\\5:\\6"
          )
        )

      signed =
        KMS.sigv4(
          "PUT",
          url,
          [
            {"content-type", call.headers["content-type"]},
            {"x-amz-content-sha256", call.headers["x-amz-content-sha256"]}
          ],
          call.body,
          %{
            access_key: "AKID",
            secret_key: "SECRETSECRETSECRET",
            token: nil,
            region: "eu-west-1",
            service: "s3"
          },
          DateTime.from_naive!(naive, "Etc/UTC")
        )

      assert {"authorization", call.headers["authorization"]} == List.last(signed)

      assert call.headers["x-amz-content-sha256"] ==
               Base.encode16(:crypto.hash(:sha256, call.body), case: :lower)
    end
  end

  test "syslog over tcp (octet counting) and udp", c do
    {:ok, ls} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, tcp_port} = :inet.port(ls)

    reader =
      Task.async(fn ->
        {:ok, s} = :gen_tcp.accept(ls, 5_000)
        read_all(s, "")
      end)

    {:ok, tcp} =
      Sinks.create(c.org.id, %{
        name: "syslog",
        kind: "syslog",
        config: %{
          "host" => "127.0.0.1",
          "port" => tcp_port,
          "protocol" => "tcp",
          "facility" => 10
        },
        backfill: true
      })

    assert {:ok, 3} = Sinks.deliver(tcp)
    data = Task.await(reader)
    msgs = frames(data, [])
    assert length(msgs) == 3
    # facility 10 (authpriv) * 8 + severity 5 (notice)
    assert Enum.all?(msgs, &String.starts_with?(&1, "<85>1 2026-03-01T1"))
    assert hd(msgs) =~ ~r/ ket - audit - \{"actor_id":"mem_x"/

    {:ok, u} = :gen_udp.open(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, udp_port} = :inet.port(u)

    {:ok, udp} =
      Sinks.create(c.org.id, %{
        name: "udp",
        kind: "syslog",
        config: %{"host" => "127.0.0.1", "port" => udp_port, "protocol" => "udp"},
        backfill: true
      })

    assert {:ok, 3} = Sinks.deliver(udp)

    for _ <- 1..3 do
      assert {:ok, {_, _, "<109>1 " <> _}} = :gen_udp.recv(u, 0, 5_000)
    end

    assert {:error, %{code: :invalid_input}} =
             Sinks.create(c.org.id, %{
               name: "bad",
               kind: "syslog",
               config: %{"host" => "h", "protocol" => "x"}
             })

    # without an explicit protocol, syslog is encrypted
    assert {:ok, %{config: %{"protocol" => "tls"}}} =
             Sinks.create(c.org.id, %{name: "d", kind: "syslog", config: %{"host" => "h"}})
  end

  defp read_all(s, acc) do
    case :gen_tcp.recv(s, 0, 5_000) do
      {:ok, d} -> read_all(s, acc <> d)
      {:error, :closed} -> acc
    end
  end

  defp frames("", acc), do: Enum.reverse(acc)

  defp frames(data, acc) do
    [len, rest] = String.split(data, " ", parts: 2)
    n = String.to_integer(len)
    <<msg::binary-size(^n), tail::binary>> = rest
    frames(tail, [msg | acc])
  end
end
