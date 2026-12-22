defmodule Ket.GitSource.BranchMapTest do
  # The branch map of a forge-primary project (14 §7.1): the default convention, first match, captures, the way back
  # from a local branch and what is refused.
  use ExUnit.Case, async: true

  alias Ket.GitSource.BranchMap

  defp local(map, name), do: with({l, _, _} <- BranchMap.local(map, name), do: l)

  test "without entries: env branches, the default branches of both sides, every other name" do
    map = BranchMap.entries([], "trunk", "main")

    assert local(map, "env/production") == "env/production"
    assert local(map, "trunk") == "main"
    assert local(map, "feature/a") == "feature/a"
    assert BranchMap.forge(map, "main") == "trunk"
    assert BranchMap.forge(map, "env/production") == "env/production"
    assert BranchMap.forge(map, "feature/a") == "feature/a"
  end

  test "the first match wins, captures fill templates, and only `env` entries reach an environment" do
    map = [
      %{"forge" => "production", "env" => "production", "auto_deploy" => "canary"},
      %{"forge" => "stage-*", "env" => "$1"},
      %{"forge" => "team/*/wip/*", "local" => "$2-of-$1"},
      %{"forge" => "*", "local" => "$1"}
    ]

    assert {"env/production", 0, %{"auto_deploy" => "canary"}} =
             BranchMap.local(map, "production")

    assert local(map, "stage-eu") == "env/eu"
    assert local(map, "team/a/wip/b") == "b-of-a"
    assert local(map, "env/dev") == nil

    assert BranchMap.forge(map, "env/production") == "production"
    assert BranchMap.forge(map, "env/eu") == "stage-eu"
    assert BranchMap.forge(map, "b-of-a") == "team/a/wip/b"

    # the forge's `production` is taken by the first entry: a local branch of that name has no way there
    assert BranchMap.forge(map, "production") == nil
  end

  test "validate refuses what cannot work and says which entry" do
    ok = [%{forge: "main", local: "main"}, %{forge: "prod", env: "production", canary_percent: 5}]

    assert {:ok,
            [
              %{"forge" => "main", "local" => "main"},
              %{"forge" => "prod", "env" => "production", "canary_percent" => 5}
            ]} = BranchMap.validate(ok, ["production"])

    for {entry, why} <- [
          {%{forge: "main"}, "either `env` or `local`"},
          {%{forge: "main", env: "production", local: "main"}, "either `env` or `local`"},
          {%{forge: "main", env: "nope"}, "no environment nope"},
          {%{forge: "main", local: "env/production"}, "other than env/*"},
          {%{forge: "main", local: "a..b"}, "must be a branch name"},
          {%{forge: "", local: "main"}, "need `forge`"}
        ] do
      assert {:error, %Ket.Error{code: :invalid_input, message: msg}} =
               BranchMap.validate([entry], ["production"])

      assert msg =~ why
    end
  end
end
