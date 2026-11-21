defmodule Ket.RepoTest do
  # The adapter-neutral rules (01 §5.3), run unchanged on whichever adapter KET_TEST_DB picked.
  use Ket.RepoCase, async: true

  import Ket.Repo.Dialect
  alias Ket.RepoCase.Fixture, as: F

  defp fixture!(attrs) do
    Repo.insert!(
      struct(F, Map.merge(%{slug: "s#{System.unique_integer([:positive])}", kind: :a}, attrs))
    )
  end

  test "insert, get, update and delete round-trip through the facade" do
    f =
      fixture!(%{
        settings: %{"plan" => "pro", "n" => 1},
        tags: ["x", "y"],
        active: true,
        cost_micros: 1_500_000
      })

    loaded = Repo.get!(F, f.id)

    assert %{settings: %{"plan" => "pro", "n" => 1}, tags: ["x", "y"], active: true, kind: :a} =
             loaded

    assert loaded.cost_micros == 1_500_000
    assert loaded.inserted_at == f.inserted_at

    {:ok, _} = loaded |> Ecto.Changeset.change(active: false) |> Repo.update()
    assert Repo.all(from f in F, where: f.active == false, select: f.id) == [f.id]

    {:ok, _} = Repo.delete(loaded)
    refute Repo.exists?(F)
  end

  test "IDs are stored as uuid / 16-byte BLOB" do
    f = fixture!(%{ref_id: Ecto.UUID.generate()})

    {sql, stored} =
      if Repo.dialect() == :postgres,
        do: {"SELECT pg_typeof(id)::text, pg_typeof(ref_id)::text FROM repo_fixtures", "uuid"},
        else:
          {"SELECT typeof(id) || length(id), typeof(ref_id) || length(ref_id) FROM repo_fixtures",
           "blob16"}

    assert %{rows: [[^stored, ^stored]]} = Repo.query!(sql)
    assert Repo.get_by!(F, ref_id: f.ref_id).id == f.id
  end

  test "foreign keys are enforced" do
    assert_raise Ecto.ConstraintError, fn -> fixture!(%{parent_id: Ecto.UUID.generate()}) end
  end

  test "enum columns reject values outside the CHECK" do
    # :c passes Ecto.Enum but not the column CHECK
    assert_raise Ecto.ConstraintError, fn -> fixture!(%{kind: :c}) end
  end

  test "usec UTC timestamps compare and sort in time order" do
    t0 = ~U[2026-01-01 00:00:00.000000Z]
    old = fixture!(%{inserted_at: t0})
    new = fixture!(%{inserted_at: DateTime.add(t0, 1, :microsecond)})

    assert Repo.all(from f in F, order_by: [desc: f.inserted_at], select: f.id) == [
             new.id,
             old.id
           ]

    assert Repo.all(from f in F, where: f.inserted_at > ^t0, select: f.id) == [new.id]
    assert Repo.get!(F, old.id).inserted_at == t0
  end

  test "json_get/2 reads a top-level string field" do
    pro = fixture!(%{settings: %{"plan" => "pro"}})
    fixture!(%{settings: %{"plan" => "free"}})

    assert Repo.all(from f in F, where: json_get(f.settings, "plan") == "pro", select: f.id) == [
             pro.id
           ]
  end

  test "upsert on a conflict target and RETURNING" do
    f = fixture!(%{slug: "dup"})
    now = DateTime.utc_now()
    row = %{id: Ecto.UUID.generate(), slug: "dup", kind: :b, inserted_at: now, updated_at: now}

    assert {1, [%{id: id, kind: :b}]} =
             Repo.insert_all(F, [row],
               on_conflict: {:replace, [:kind]},
               conflict_target: [:slug],
               returning: [:id, :kind]
             )

    assert id == f.id
  end

  test "transaction rollback" do
    assert {:error, :nope} =
             Repo.transaction(fn ->
               fixture!(%{})
               Repo.rollback(:nope)
             end)

    refute Repo.exists?(F)
  end

  if Ket.Repo.dialect() == :sqlite do
    test "local libSQL files run in WAL mode with synchronous=NORMAL" do
      assert %{rows: [["wal"]]} = Repo.query!("PRAGMA journal_mode")
      assert %{rows: [[1]]} = Repo.query!("PRAGMA synchronous")
    end
  end
end
