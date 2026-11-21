defmodule Ket.RepoAfterCommitTest do
  use Ket.RepoCase, async: true

  defp hook(tag), do: Repo.after_commit(fn -> send(self(), tag) end)

  test "outside a transaction the callback runs at once" do
    assert :ok = hook(:now)
    assert_received :now
  end

  test "inside, callbacks run in order after the outermost commit" do
    assert {:ok, :done} =
             Repo.transact(fn ->
               hook(1)
               {:ok, _} = Repo.transaction(fn -> hook(2) end)
               refute_received _
               {:ok, :done}
             end)

    assert_received 1
    assert_received 2
  end

  test "a rollback, an error return or a raise drops them" do
    assert {:error, :x} = Repo.transaction(fn -> hook(:a) && Repo.rollback(:x) end)
    assert {:error, :y} = Repo.transact(fn -> hook(:b) && {:error, :y} end)
    assert_raise RuntimeError, fn -> Repo.transact(fn -> hook(:c) && raise "boom" end) end

    # a failed nested transaction rolls the outer one back too (no savepoint)
    assert {:error, _} =
             Repo.transact(fn ->
               hook(:d)
               Repo.transact(fn -> hook(:e) && {:error, :inner} end)
               {:ok, nil}
             end)

    refute_received _
    # the stack is empty again
    assert :ok = hook(:after)
    assert_received :after
  end

  test "a rolled-back savepoint drops only its own callbacks and keeps the outer work" do
    assert {:ok, :done} =
             Repo.transact(fn ->
               hook(:outer)
               assert {:error, :no} = Repo.savepoint(fn -> hook(:inner_bad) && {:error, :no} end)
               assert {:ok, _} = Repo.savepoint(fn -> {:ok, hook(:inner_ok)} end)
               {:ok, :done}
             end)

    assert_received :outer
    assert_received :inner_ok
    refute_received :inner_bad
  end
end
