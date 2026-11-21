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

  test "revocation reaches every node within 1 s" do
    peers = for i <- 1..@peers, do: start_peer(i)
    nodes = Enum.map(peers, &elem(&1, 1))
    for n <- nodes, m <- [node() | nodes], n != m, do: :erpc.call(n, Node, :connect, [m])

    on_peers = fn token ->
      Enum.map(peers, fn {pid, _} -> :peer.call(pid, Keys, :authenticate, [token]) end)
    end

    {:ok, org} = Ket.Tenancy.create_org(%{slug: "acme", name: "Acme"})
    mem = Repo.insert!(%Ket.Tenancy.Member{email: "a@b.c"})
    Repo.insert!(%Ket.Tenancy.Membership{org_id: org.id, member_id: mem.id, role: "owner"})

    {:ok, token, key} =
      Keys.issue(%{
        kind: :pat,
        org_id: org.id,
        member_id: mem.id,
        name: "p",
        expires_at: DateTime.add(DateTime.utc_now(), 3600)
      })

    # pg scopes need a moment to see each other: re-broadcast until every node has the key
    assert eventually(
             fn ->
               Keys.broadcast({:put, hd(Keys.load(key.id))})
               Enum.all?(on_peers.(token), &match?({:ok, _}, &1))
             end,
             5_000
           )

    t0 = System.monotonic_time(:millisecond)
    :ok = Keys.revoke(key.id)
    assert eventually(fn -> Enum.all?(on_peers.(token), &(&1 == :error)) end, 1_000)
    IO.puts("revoked on #{@peers} peers in #{System.monotonic_time(:millisecond) - t0} ms")
    assert Keys.authenticate(token) == :error
  end
end
