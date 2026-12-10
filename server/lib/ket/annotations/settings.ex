defmodule Ket.Annotations.Settings do
  @moduledoc """
  The project setting `annotations` (`annotation_settings`, 22 §19): per automatic kind `enabled` (default true,
  `ai_routing` false) and `envs` (the env ids its rows show in; nil = the default: production-kind envs for
  `deploy`, `flag` and `script_deploy`, every env for the rest), and `retention_days` of automatic rows (default
  730, 30..3650). Stored sparse: `kinds` holds only what differs from the defaults.
  """
  use Ket.ID.Schema, prefix: "cfg"

  alias Ket.Annotations.Annotation

  @type t :: %__MODULE__{}

  @off_by_default ~w(ai_routing)
  @production_only ~w(deploy flag script_deploy)

  schema "annotation_settings" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :kinds, Ket.Types.JSON, default: %{}
    field :retention_days, :integer, default: 730
    timestamps()
  end

  @doc "Whether `kind` is on by default."
  def default_enabled?(kind), do: kind not in @off_by_default

  @doc "Whether `kind` shows in production-kind envs only by default."
  def production_only?(kind), do: kind in @production_only

  @doc false
  def changeset(s, attrs) do
    s
    |> cast(attrs, [:kinds, :retention_days])
    |> validate_number(:retention_days, greater_than_or_equal_to: 30, less_than_or_equal_to: 3650)
    |> validate_change(:kinds, &check_kinds/2)
    |> unique_constraint(:project_id)
  end

  defp check_kinds(:kinds, kinds) when is_map(kinds) do
    bad =
      Enum.find(kinds, fn {k, v} ->
        k not in Annotation.auto_kinds() or not entry?(v)
      end)

    case bad do
      nil ->
        []

      {k, _} ->
        [
          kinds:
            "#{k}: kinds maps an automatic kind (#{Enum.join(Annotation.auto_kinds(), ", ")}) to " <>
              "{enabled?: boolean, envs?: [env id] | null}"
        ]
    end
  end

  defp check_kinds(:kinds, _), do: [kinds: "must be an object"]

  defp entry?(v) when is_map(v) do
    Enum.all?(v, fn
      {"enabled", b} -> is_boolean(b)
      {"envs", nil} -> true
      {"envs", l} -> is_list(l) and length(l) <= 100 and Enum.all?(l, &is_binary/1)
      _ -> false
    end)
  end

  defp entry?(_), do: false
end
