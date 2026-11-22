defmodule Ket.IdempotencyTest do
  use Ket.RepoCase, async: true

  alias Ket.Idempotency

  @now ~U[2026-11-22 10:00:00.000000Z]

  test "claim, store, replay; another request with the key conflicts" do
    assert :new = Idempotency.begin("sk:a", "k", "h1", @now)

    assert {:error, %{code: :conflict, details: %{retry_after: 1}}} =
             Idempotency.begin("sk:a", "k", "h1", @now)

    assert :ok = Idempotency.finish("sk:a", "k", @now, 200, ~s({"ok":1}))
    assert {:replay, 200, ~s({"ok":1})} = Idempotency.begin("sk:a", "k", "h1", @now)
    assert {:error, %{code: :conflict}} = Idempotency.begin("sk:a", "k", "h2", @now)
    # another caller's key of the same name is its own
    assert :new = Idempotency.begin("sk:b", "k", "h2", @now)
  end

  test "a 5xx releases the key; a claim that died is taken over after 10 min" do
    assert :new = Idempotency.begin("s", "k", "h", @now)
    assert :ok = Idempotency.finish("s", "k", @now, 503, "{}")
    assert :new = Idempotency.begin("s", "k", "h", @now)

    assert {:error, _} = Idempotency.begin("s", "k", "h", DateTime.add(@now, 599))
    assert :new = Idempotency.begin("s", "k", "h", DateTime.add(@now, 600))
  end

  test "a stale finisher never overwrites the claim that took over; release frees the key" do
    assert :new = Idempotency.begin("s", "k", "h", @now)
    later = DateTime.add(@now, 600)
    assert :new = Idempotency.begin("s", "k", "h", later)
    # the first (taken over) request finishes late: no effect
    assert :ok = Idempotency.finish("s", "k", @now, 200, "old")
    assert {:error, %{details: %{retry_after: 1}}} = Idempotency.begin("s", "k", "h", later)
    assert :ok = Idempotency.finish("s", "k", later, 200, "new")
    assert {:replay, 200, "new"} = Idempotency.begin("s", "k", "h", later)

    assert :new = Idempotency.begin("s", "r", "h", @now)
    assert :ok = Idempotency.release("s", "r", @now)
    assert :new = Idempotency.begin("s", "r", "h", @now)
  end

  test "a response stored without a body (a secret) is a conflict, never a replay" do
    assert :new = Idempotency.begin("s", "k", "h", @now)
    assert :ok = Idempotency.finish("s", "k", @now, 200, nil)
    assert {:error, %{code: :conflict} = e} = Idempotency.begin("s", "k", "h", @now)
    refute Map.has_key?(e.details, :retry_after)
  end

  test "keys expire after 24 h: reusable, then pruned" do
    assert :new = Idempotency.begin("s", "old", "h", @now)
    Idempotency.finish("s", "old", @now, 200, "{}")
    assert :new = Idempotency.begin("s", "fresh", "h", DateTime.add(@now, 3_600))

    later = DateTime.add(@now, Idempotency.ttl_s())
    assert :new = Idempotency.begin("s", "old", "other", later)

    assert Idempotency.prune(DateTime.add(later, Idempotency.ttl_s() + 1)) == 2
  end
end
