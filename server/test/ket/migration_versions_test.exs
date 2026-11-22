defmodule Ket.MigrationVersionsTest do
  use ExUnit.Case, async: true

  # Ecto records migrations by version: two files with one version means one of them never runs on upgraded databases.
  test "every app DB migration has its own version" do
    versions =
      Path.wildcard(Path.join(:code.priv_dir(:ket), "repo/migrations/*.exs"))
      |> Enum.map(&(&1 |> Path.basename() |> String.split("_", parts: 2) |> hd()))

    assert versions -- Enum.uniq(versions) == []
  end
end
