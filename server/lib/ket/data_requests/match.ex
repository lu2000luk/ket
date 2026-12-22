defmodule Ket.DataRequests.Match do
  @moduledoc """
  Who a submission is about (14 §17.3): its app user id and email address resolved by `Ket.Compliance.Subject`. A
  proven identifier decides; one that only the requester's word stands for never picks a person on its own. An
  identifier that names nobody next to one that names somebody is a conflict too: else an export could go to a typed
  address, and the outcome would tell whether a guessed id exists. Only the app's own word (`app:`) may leave one open.
  """
  alias Ket.Compliance.Subject
  alias Ket.Error

  @none %{set: nil, subject: nil, conflict: false, unsupported: false}

  @doc """
  `set`: the person (nil: nobody), `subject`: `{kind, value}` that names them, `conflict`: the identifiers do not all
  name one person or only an unproven one names somebody, `unsupported`: the analytics database cannot look people up.
  """
  @spec find(String.t(), map(), [String.t()]) :: {:ok, map()} | {:error, Error.t()}
  def find(env_id, identity, verified_via) do
    if Ket.Analytics.capabilities().name == :clickhouse do
      with {:ok, a} <- lookup(env_id, :app_user_id, identity["app_user_id"], verified_via),
           {:ok, b} <- lookup(env_id, :email, identity["email"], verified_via),
           do: {:ok, matched(a ++ b, missing?(identity, a ++ b, verified_via))}
    else
      {:ok, %{@none | unsupported: true}}
    end
  end

  defp missing?(identity, people, via) do
    given = Enum.count(~w(app_user_id email), &is_map_key(identity, &1))
    length(people) < given and not Enum.any?(via, &app?/1)
  end

  defp lookup(_env_id, _kind, nil, _via), do: {:ok, []}

  defp lookup(env_id, kind, v, via) do
    with {:ok, set} <- resolve(env_id, kind, v) do
      {:ok,
       if(set,
         do: [%{kind: kind, value: v, set: set, proven: proven?(via, to_string(kind))}],
         else: []
       )}
    end
  end

  defp resolve(env_id, kind, v) do
    case Subject.resolve(env_id, {kind, v}) do
      {:ok, set} -> {:ok, if(Subject.empty?(set), do: nil, else: set)}
      {:error, %Error{code: c}} when c in [:not_found, :invalid_input, :invalid_id] -> {:ok, nil}
      e -> e
    end
  end

  @doc "Whether the proofs `via` cover identifier `key`. With none (a sale opt-out), every identifier counts the same."
  @spec proven?([String.t()], String.t()) :: boolean()
  def proven?([], _key), do: true
  def proven?(via, "email"), do: Enum.any?(via, &(&1 == "email" or app?(&1)))
  def proven?(via, _key), do: Enum.any?(via, &(&1 == "user_token" or app?(&1)))
  defp app?(v), do: String.starts_with?(v, "app:")

  defp matched([], _missing?), do: @none

  defp matched(people, missing?) do
    chosen = Enum.find(people, & &1.proven)

    if chosen != nil and not missing? and same_person?(people),
      do: %{@none | set: chosen.set, subject: {chosen.kind, chosen.value}},
      else: %{@none | conflict: true}
  end

  defp same_person?([a | rest]),
    do: Enum.all?(rest, &(not MapSet.disjoint?(ids(a.set), ids(&1.set))))

  defp ids(set), do: MapSet.new(set.user_ids ++ set.app_user_ids)
end
