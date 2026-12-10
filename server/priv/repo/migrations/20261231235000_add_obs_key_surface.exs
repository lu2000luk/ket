defmodule Ket.Repo.Migrations.AddObsKeySurface do
  use Ecto.Migration

  import Ecto.Query

  alias Ket.Keys.Key

  # 21 §5.3.1 (#403): the `obs` surface (the `/obs/v1/` Tempo and Jaeger query APIs) is new. Live `sk` and `sat`
  # keys that hold `analytics:read` could already read the same data over REST, so they get it; other keys do not.
  def up, do: migrate(repo())

  def down, do: :ok

  @doc false
  def migrate(repo) do
    from(k in Key,
      where: k.kind in [:sk, :sat] and is_nil(k.revoked_at),
      select: {k.id, k.kind, k.scopes, k.grants, k.surfaces}
    )
    |> repo.all()
    |> Enum.filter(&reads?/1)
    |> Enum.each(fn {id, _kind, _scopes, _grants, surfaces} ->
      repo.update_all(from(k in Key, where: k.id == ^id), set: [surfaces: surfaces ++ ["obs"]])
    end)
  end

  defp reads?({_id, _kind, _scopes, _grants, surfaces}) when not is_list(surfaces), do: false

  defp reads?({_id, kind, scopes, grants, surfaces}) do
    "obs" not in surfaces and
      case grants do
        list when is_list(list) ->
          Enum.any?(list, &(&1["role"] != nil or &1["perm"] in ["analytics:read", "analytics:*"]))

        # legacy `scopes` (no grants): only secret keys
        _ ->
          kind == :sk and is_list(scopes) and
            Enum.any?(scopes, &(&1 in ["all", "analytics:read", "analytics:*"]))
      end
  end
end
