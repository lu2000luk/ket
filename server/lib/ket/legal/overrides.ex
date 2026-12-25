defmodule Ket.Legal.Overrides do
  @moduledoc """
  What the owner says about generated lists (22 §13.1, §13.3), one map per list in `legal_settings`: key → fields that
  replace the generated ones (`"hidden" => true` leaves the entry out of documents), or a whole entry the install
  cannot see (`"manual" => true`, key `manual:<n>`).
  """
  import Ecto.Query, only: [from: 2, lock: 2]

  alias Ket.{Error, Repo}
  alias Ket.Legal.{Documents, Settings}

  @max 500

  @doc """
  `entries` (atom keys, each with a `key`) with `overrides` applied and the manual ones added; each gains `source`
  (`generated`, `manual`), `hidden` and `overridden` (the replaced fields). `fields` are the replaceable ones, `base` a
  manual entry's defaults.
  """
  @spec apply([map()], map(), [atom()], map()) :: [map()]
  def apply(entries, overrides, fields, base) do
    generated =
      for e <- entries do
        o = overrides[e.key] || %{}
        own = for f <- fields, Map.has_key?(o, to_string(f)), do: f

        own
        |> Enum.reduce(e, &Map.put(&2, &1, o[to_string(&1)]))
        |> Map.merge(%{
          source: "generated",
          hidden: Map.get(o, "hidden", e[:hidden] || false),
          overridden: own
        })
      end

    manual =
      for {key, %{"manual" => true} = o} <- overrides do
        base
        |> Map.merge(Map.new(fields, &{&1, o[to_string(&1)] || base[&1]}))
        |> Map.merge(%{key: key, source: "manual", hidden: o["hidden"] || false, overridden: []})
      end

    generated ++ manual
  end

  @doc """
  Changes entry `key` (nil: a new manual one) of the settings column `list`: `patch` holds the fields to set (nil gives
  the generated value back), `remove: true` drops a manual entry or every change of a generated one. `known` are the
  generated keys, `required` the fields of a manual entry. Answers `{:ok, key, old, new}`.
  """
  @spec update(String.t(), atom(), String.t() | nil, map(), map()) ::
          {:ok, String.t(), map() | nil, map() | nil} | {:error, Error.t() | Ecto.Changeset.t()}
  def update(project_id, list, key, patch, %{known: known, required: required}) do
    settings = lock_settings(project_id)
    all = Map.fetch!(settings, list)
    known = if key, do: known, else: [new_key(all)]
    key = key || hd(known)
    old = all[key]

    new =
      if patch[:remove], do: nil, else: merge(old || %{"manual" => not generated?(key)}, patch)

    with :ok <- exists(key, old, known),
         :ok <- complete(new, required),
         :ok <- room(all, key),
         all = if(new in [nil, %{}], do: Map.delete(all, key), else: Map.put(all, key, new)),
         {:ok, _} <- settings |> Settings.changeset(%{list => all}) |> Repo.insert_or_update(),
         do: {:ok, key, old, all[key]}
  end

  @doc "The project's settings row, locked for a read-modify-write."
  def lock_settings(project_id) do
    q = from(s in Settings, where: s.project_id == ^project_id)
    q = if Repo.dialect() == :postgres, do: lock(q, "FOR UPDATE"), else: q
    Repo.one(q) || Documents.settings(project_id)
  end

  defp generated?("manual:" <> _), do: false
  defp generated?(_), do: true

  defp new_key(all) do
    n = for "manual:" <> n <- Map.keys(all), {n, ""} <- [Integer.parse(n)], do: n
    "manual:#{Enum.max(n, fn -> 0 end) + 1}"
  end

  defp merge(old, patch) do
    patch
    |> Map.delete(:remove)
    |> Enum.reduce(old, fn
      {k, nil}, acc -> Map.delete(acc, to_string(k))
      {k, %Date{} = v}, acc -> Map.put(acc, to_string(k), Date.to_iso8601(v))
      {k, v}, acc -> Map.put(acc, to_string(k), v)
    end)
    |> Map.reject(fn {k, v} -> k in ~w(hidden manual) and v == false end)
  end

  defp exists(key, old, known) do
    if old != nil or key in known,
      do: :ok,
      else:
        {:error,
         Error.new(
           :not_found,
           "there is no entry #{inspect(key)}: take the key from the list, or leave it out to add one"
         )}
  end

  defp complete(%{"manual" => true} = e, required) do
    case Enum.reject(
           required,
           &(is_binary(e[to_string(&1)]) and String.trim(e[to_string(&1)]) != "")
         ) do
      [] ->
        :ok

      missing ->
        {:error, Error.new(:invalid_input, "an entry you add needs #{Enum.join(missing, ", ")}")}
    end
  end

  defp complete(_, _), do: :ok

  defp room(all, key) do
    if map_size(all) >= @max and not Map.has_key?(all, key),
      do:
        {:error,
         Error.new(
           :conflict,
           "the project has #{@max} entries of its own, the most it can hold: remove some first"
         )},
      else: :ok
  end
end
