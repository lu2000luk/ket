defmodule Ket.Shard.ProfileSource do
  @moduledoc """
  What `Ket.Shard.user_profile/3` fetches on a miss: `Ket.Users.profile_for_eval/2` (02 §9.3) once the user tables
  exist; until then no source is configured and every lookup is a miss.
  """
  @callback profile_for_eval(env_id :: String.t(), user_id :: String.t()) ::
              {:ok, map()} | {:error, term()}
end
