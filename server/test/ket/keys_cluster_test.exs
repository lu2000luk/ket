defmodule Ket.KeysClusterTest do
  # Needs a distributed test node: `epmd -daemon` plus a short name (started below if the VM is not alive).
  # Peers run only PubSub and the key cache (no DB); they learn the key from the issue broadcast.
  use Ket.RepoCase, async: false

  alias Ket.Keys

  @peers 3

  setup_all do
    unless Node.alive?() do
      System.cmd("epmd", ["-daemon"])
      {:ok, _} = Node.start(:"ket_test_#{System.unique_integer([:positive])}", :shortnames)
    end

    :ok
  end

  defp start_peer(i) do
    paths = Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
    name = :"ket_peer#{i}_#{System.unique_integer([:positive])}"
    {:ok, pid, node} = :peer.start_link(%{name: name, args: paths, connection: :standard_io})
    {:ok, _} = :peer.call(pid, :application, :ensure_all_started, [:elixir])
    {:ok, _} = :peer.call(pid, :application, :ensure_all_started, [:phoenix_pubsub])

    :ok = :peer.call(pid, Ket.PeerBoot, :start, [])
    {pid, node}
  end

  defp eventually(fun, deadline_ms),
    do: poll(fun, System.monotonic_time(:millisecond) + deadline_ms)

  defp poll(fun, stop) do
    cond do
      fun.() -> true
      System.monotonic_time(:millisecond) > stop -> false
      true -> Process.sleep(5) && poll(fun, stop)
    end
  end

  # peers connected to each other; returns a function authenticating a token on every peer
  defp cluster do
    peers = for i <- 1..@peers, do: start_peer(i)
    nodes = Enum.map(peers, &elem(&1, 1))
    for n <- nodes, m <- [node() | nodes], n != m, do: :erpc.call(n, Node, :connect, [m])

    fn token ->
      Enum.map(peers, fn {pid, _} -> :peer.call(pid, Keys, :authenticate, [token]) end)
    end
  end

  # a valid PAT (member of the org, expires within its 1 y lifetime)
  defp issue(org) do
    mem = Repo.insert!(%Ket.Tenancy.Member{email: "m#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Ket.Tenancy.Membership{org_id: org.id, member_id: mem.id, role: "owner"})

    {:ok, token, key} =
      Keys.issue(%{
        kind: :pat,
        org_id: org.id,
        member_id: mem.id,
        name: "p",
        expires_at: DateTime.add(DateTime.utc_now(), 3600)
      })

    {token, key}
  end

  # pg scopes need a moment to see each other: re-broadcast until every node has the keys
  defp everywhere(on_peers, keys) do
    eventually(
      fn ->
        for {_, key} <- keys, do: Keys.broadcast({:put, hd(Keys.load(key.id))})
        Enum.all?(keys, fn {token, _} -> Enum.all?(on_peers.(token), &match?({:ok, _}, &1)) end)
      end,
      5_000
    )
  end

  defp rejected_everywhere?(on_peers, token), do: Enum.all?(on_peers.(token), &(&1 == :error))

  test "revocation reaches every node within 1 s" do
    on_peers = cluster()
    {:ok, org} = Ket.Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {token, key} = issue(org)
    assert everywhere(on_peers, [{token, key}])

    t0 = System.monotonic_time(:millisecond)
    :ok = Keys.revoke(key.id)
    assert eventually(fn -> rejected_everywhere?(on_peers, token) end, 1_000)
    IO.puts("revoked on #{@peers} peers in #{System.monotonic_time(:millisecond) - t0} ms")
    assert Keys.authenticate(token) == :error
  end

  # Peers apply messages from one sender in order, so a raw broadcast sent after a deferred one is a sync point:
  # once the peers have applied it, the deferred one would have arrived before it.
  test "no node hears about a key change before its transaction commits" do
    on_peers = cluster()
    {:ok, org} = Ket.Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {token, key} = issue(org)
    {marker, marker_key} = issue(org)
    assert everywhere(on_peers, [{token, key}, {marker, marker_key}])

    {:ok, _} =
      Repo.transact(fn ->
        :ok = Keys.revoke(key.id)
        Phoenix.PubSub.broadcast(Ket.PubSub, Keys.Cache.topic(), {:revoke, marker_key.token_hash})
        assert eventually(fn -> rejected_everywhere?(on_peers, marker) end, 1_000)
        assert Enum.all?(on_peers.(token), &match?({:ok, _}, &1))
        assert {:ok, _} = Keys.authenticate(token)
        {:ok, nil}
      end)

    assert eventually(fn -> rejected_everywhere?(on_peers, token) end, 1_000)

    # an issue that rolls back is never broadcast; the committed revoke after it is the sync point
    {:error, :nope} =
      Repo.transact(fn ->
        {ghost, _} = issue(org)
        send(self(), {:ghost, ghost})
        {:error, :nope}
      end)

    assert_received {:ghost, ghost}
    {other, other_key} = issue(org)
    assert everywhere(on_peers, [{other, other_key}])
    :ok = Keys.revoke(other_key.id)
    assert eventually(fn -> rejected_everywhere?(on_peers, other) end, 1_000)
    assert rejected_everywhere?(on_peers, ghost)
    assert Keys.authenticate(ghost) == :error
  end
end
