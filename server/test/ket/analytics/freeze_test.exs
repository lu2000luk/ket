defmodule Ket.Analytics.FreezeTest do
  # The analytics write freeze (11 §10.5, #200): stored in the app DB, applied on this node, every write through
  # Ket.Analytics refused while it holds, the wait for the writers in flight, and the Ops in REST/MCP.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Analytics.{Error, Freeze}
  alias Ket.Audit.Entry
  alias Ket.Tenancy.{Member, Membership}

  setup do
    on_exit(fn -> if Freeze.frozen?(), do: Freeze.unfreeze("test") end)
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    %{org: org}
  end

  defp member(c, role) do
    m = Repo.insert!(%Member{email: "#{role}#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: c.org.id, member_id: m.id, role: role})
    %Actor{kind: :member, id: m.id, org_id: c.org.id, request_id: "req-1"}
  end

  test "freeze is stored, applied here and refuses analytics writes; unfreeze lifts it" do
    refute Freeze.frozen?()
    assert {:ok, nil} = Freeze.stored()

    assert :ok = Freeze.freeze("cli")
    assert Freeze.frozen?()
    assert %{frozen: true, by: "cli", since: %DateTime{} = since} = Freeze.status()
    assert {:ok, %{by: "cli", since: ^since}} = Freeze.stored()

    # a second freeze keeps the first
    assert :ok = Freeze.freeze("other")
    assert %{by: "cli"} = Freeze.status()

    for write <- [
          fn -> Ket.Analytics.insert("events", [], columns: [], types: []) end,
          fn -> Ket.Analytics.insert_encoded("events", "", columns: []) end,
          fn -> Ket.Analytics.insert_select("events", {"SELECT 1", %{}}) end,
          fn -> Ket.Analytics.delete("events", {"1 = 1", %{}}) end,
          fn -> Ket.Analytics.update("events", "event = 'x'", {"1 = 1", %{}}) end,
          fn -> Ket.Analytics.purge_physical("events") end
        ] do
      assert {:error, %Error{kind: :frozen}} = write.()
    end

    assert_raise Error, fn -> Ket.Analytics.insert!("events", [], columns: [], types: []) end

    assert :ok = Freeze.unfreeze("cli")
    refute Freeze.frozen?()
    assert {:ok, nil} = Freeze.stored()
    assert %{frozen: false, by: nil, since: nil} = Freeze.status()
  end

  test "a node that starts while frozen loads the stored freeze" do
    :ok = Freeze.freeze("cli")
    # what the server's start does on a fresh node
    :persistent_term.erase({Freeze, :state})
    refute Freeze.frozen?()

    {:noreply, _} = Freeze.handle_continue(:load, load: true)
    assert Freeze.frozen?()

    # a broadcast from another node lifts it here
    {:noreply, _} = Freeze.handle_info({:analytics_freeze, nil, :other@host}, [])
    refute Freeze.frozen?()
    Repo.delete_all("analytics_freezes")
  end

  # review fix: freeze returns only once this node's batchers have no insert in flight
  test "freeze waits for this node's analytics writers to quiesce" do
    me = self()

    writer = fn answer ->
      spawn_link(fn ->
        Ket.Cluster.join_group(:ket_analytics_writers)
        send(me, :joined)

        receive do
          {:"$gen_call", from, :quiesce} ->
            send(me, {:quiesced, answer})
            GenServer.reply(from, answer)
        end

        receive do: (:stop -> :ok)
      end)
    end

    pid = writer.(:ok)
    assert_receive :joined
    assert :ok = Freeze.freeze("cli")
    assert_received {:quiesced, :ok}
    send(pid, :stop)
    :ok = Freeze.unfreeze("cli")

    busy = writer.(:busy)
    assert_receive :joined
    assert {:error, :busy} = Freeze.freeze("cli")
    assert_received {:quiesced, :busy}
    assert Freeze.frozen?()
    send(busy, :stop)
  end

  test "frozen drops are counted per table" do
    ref = :telemetry_test.attach_event_handlers(self(), [[:ket, :analytics, :frozen, :dropped]])
    assert :ok = Freeze.dropped(0, "script_logs")
    assert :ok = Freeze.dropped(5, "script_logs")

    assert_received {[:ket, :analytics, :frozen, :dropped], ^ref, %{rows: 5},
                     %{table: "script_logs"}}

    refute_received {[:ket, :analytics, :frozen, :dropped], ^ref, %{rows: 0}, _}
    assert Freeze.frozen_buffer() == 10_000
    assert :cohorts in Freeze.queues() and :compliance in Freeze.queues()
  end

  test "analytics.freeze / unfreeze / freeze_status: instance admins, audited, in REST and MCP",
       c do
    admin = member(c, "owner")
    plain = member(c, "member")
    input = %{"org_id" => c.org.id}

    assert {:error, %{code: :forbidden}} = Ops.run("analytics.freeze", plain, input)
    refute Freeze.frozen?()

    assert {:ok, %{frozen: true, by: by, since: since}} =
             Ops.run("analytics.freeze", admin, input)

    assert by == "member:#{admin.id}"
    assert is_binary(since)
    assert Freeze.frozen?()

    assert {:ok, %{frozen: true, queues: queues}} =
             Ops.run("analytics.freeze_status", admin, input)

    assert "exports" in queues

    assert {:ok, %{frozen: false, since: nil}} = Ops.run("analytics.unfreeze", admin, input)
    refute Freeze.frozen?()

    assert ["analytics.freeze", "analytics.unfreeze"] =
             Entry |> Repo.all() |> Enum.map(& &1.op) |> Enum.sort()

    for name <- ~w(analytics.freeze analytics.unfreeze analytics.freeze_status) do
      {:ok, op} = Ops.fetch(name)
      assert :rest in op.exposure and :mcp in op.exposure
      assert op.permission == "instance:admin"
    end
  end
end
