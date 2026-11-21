defmodule Ket.Users do
  @moduledoc """
  End users of customer apps (02 §8, §9). Identity resolution (derived ids, merges, canonical ids) is
  `Ket.Users.Identity`; `child_spec/1` starts its node-local hot map (every node: readers resolve ids too).
  """
  use Boundary,
    deps: [Ket.Error, Ket.ID, Ket.Repo, Ket.Shard, Ket.UserKV],
    exports: [Identity]

  defdelegate child_spec(arg), to: Ket.Users.Identity.Hot
end
