defmodule Ket.GitSource.FollowTest do
  use ExUnit.Case, async: true

  alias Ket.Git.Object
  alias Ket.GitSource.{Follow, Source}

  defp sha(n), do: <<n::160>>

  test "a fetch names where the moved refs were first, then branches, then tags" do
    tags = for i <- 1..400, do: {"refs/tags/v#{i}", sha(1000 + i)}
    heads = for i <- 1..50, do: {"refs/heads/b#{i}", sha(100 + i)}
    refs = tags ++ heads ++ [{"refs/heads/main", sha(1)}, {"refs/ket/live/x", sha(9)}]

    c = %{
      known: %{
        "refs/heads/production" => %{sha: Object.hex(sha(2))},
        "refs/heads/bad" => %{sha: nil}
      },
      locals:
        Map.new([{"refs/heads/env/production", sha(3)} | refs], fn {n, s} -> {n, %{sha: s}} end)
    }

    moved = [
      %{name: "refs/heads/production", local: "refs/heads/env/production"},
      %{name: "refs/heads/main", local: "refs/heads/main"}
    ]

    assert [a, b, d | rest] = Follow.haves(c, moved)
    assert [a, b, d] == [sha(2), sha(3), sha(1)]
    assert rest |> Enum.take(50) |> Enum.sort() == for(i <- 1..50, do: sha(100 + i))
    assert length(rest) == 450 and sha(9) not in rest
  end

  test "a timeout names the setting that ends it" do
    s = %Source{repository: "acme/app"}
    assert Follow.explain(s, "the remote timed out", :fetch_timeout_s) =~ "Raise fetch_timeout_s"
    assert Follow.explain(s, "the remote timed out") =~ "raise write_timeout_s"
  end
end
