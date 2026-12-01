defmodule Ket.CH.ChildSpecsTest do
  use ExUnit.Case, async: true

  @host System.get_env("KET_DEPS_HOST", "127.0.0.1")

  test "the pool specs start under one supervisor and each pool answers" do
    specs =
      Ket.CH.child_specs(hostname: @host, port: 18_123, username: "ket", password: "ket")

    ids = Enum.map(specs, &Supervisor.child_spec(&1, []).id)
    assert ids == Enum.uniq(ids)

    start_supervised!(%{
      id: :ch_pools,
      type: :supervisor,
      start: {Supervisor, :start_link, [specs, [strategy: :one_for_one]]}
    })

    for pool <- [Ket.CH.Write, Ket.CH.Read, Ket.CH.Batch] do
      assert {:ok, %{rows: [[1]]}} = Ch.query(pool, "SELECT 1")
    end

    # the same pools through the seam, by pool atom (#191: no ecto_ch repo any more)
    for pool <- [:write, :read, :batch] do
      assert {:ok, %Ket.Analytics.Result{rows: [[1]]}} =
               Ket.Analytics.query({"SELECT 1", %{}}, conn: pool)

      assert Ket.Analytics.ping(pool) == :ok
    end
  end
end
