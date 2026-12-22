defmodule Ket.Ops.Krm.VaultRefs do
  @moduledoc false
  # 26 §7: Ket puts the values of `vault:` references into the config it delivers, so writing one (or pointing a target
  # that has one somewhere else) sends the secret there. That is a reveal: `secrets:reveal`, human only, as for the
  # secrets of git remotes. Compared on the resolved configs, because the reference and its destination can come from
  # different levels (OTLP headers of a profile, the endpoint of a monitor). Call `seen/2` before the change and
  # `allowed/4` after it: an error rolls the Op back.
  alias Ket.{Authz, Error, Krm}

  @doc "What the env does with secrets now; `monitors` are the ids the change reaches, or `:all`."
  def seen(target, monitors), do: Krm.secret_uses(target.env_id, monitors)

  @doc "Whether `actor` may make the change that led from `seen` to the state now."
  def allowed(actor, target, monitors, seen) do
    added = MapSet.difference(seen(target, monitors), seen)

    if MapSet.size(added) == 0 or
         (not Ket.Actor.model?(actor) and Authz.can?(actor, "secrets:reveal", target)),
       do: :ok,
       else:
         {:error,
          Error.new(
            :forbidden,
            "this config sends a secret (vault:…) to a new place, which needs secrets:reveal and a person: ask " <>
              "someone with that permission to save it, or leave the reference and its destination as they are",
            %{permission: "secrets:reveal"}
          )}
  end
end
