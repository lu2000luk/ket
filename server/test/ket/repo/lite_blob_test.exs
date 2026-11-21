defmodule Ket.Repo.LiteBlobTest do
  # Binary ids must sort bytewise on both adapters, even when their bytes happen to be valid UTF-8.
  use Ket.RepoCase, async: true

  alias Ket.RepoCase.Fixture, as: F

  test "uuid values order by raw bytes, whether or not they are valid UTF-8" do
    ids = [
      <<0x7A, 1::120>>,
      <<0x01, 0xA1, 0::112>>,
      <<0xFF, 0xFE, 0::112>>,
      <<0x41, 0::120>>
    ]

    for {id, i} <- Enum.with_index(ids) do
      Repo.insert!(%F{slug: "b#{i}", kind: :a, ref_id: Ecto.UUID.load!(id)})
    end

    expected = ids |> Enum.sort() |> Enum.map(&Ecto.UUID.load!/1)
    assert expected == Repo.all(from f in F, order_by: f.ref_id, select: f.ref_id)

    if Ket.Repo.dialect() == :sqlite do
      assert %{rows: rows} = Repo.query!("SELECT DISTINCT typeof(ref_id) FROM repo_fixtures")
      assert rows == [["blob"]]
    end
  end

  test "blob/1 keeps a UTF-8-valid binary a BLOB in a raw query" do
    id = "plain-utf8-bytes"
    {ph, ph2} = if Ket.Repo.dialect() == :sqlite, do: {"?", "?"}, else: {"$1", "$2"}

    sql =
      "INSERT INTO repo_fixtures (id, ref_id, slug, kind, active, settings, inserted_at, updated_at) VALUES (#{ph}, #{ph2}, 's', 'a', false, '{}', CURRENT_TIMESTAMP, CURRENT_TIMESTAMP)"

    Repo.query!(sql, [Repo.blob("another-id-bytes"), Repo.blob(id)])

    if Ket.Repo.dialect() == :sqlite do
      assert %{rows: [["blob"]]} = Repo.query!("SELECT typeof(ref_id) FROM repo_fixtures")
    end

    assert %{rows: [[^id]]} = Repo.query!("SELECT ref_id FROM repo_fixtures")
  end
end
