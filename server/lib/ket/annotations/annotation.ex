defmodule Ket.Annotations.Annotation do
  @moduledoc """
  A chart annotation (`annotations`, `ann_`, 22 §19): a moment (`ends_at` nil) or a range on the charts of a
  project (`scope` `project`), a dashboard (`dsh_`) or an insight (`ins_`), for one env or all (`env_id` nil).
  `open` marks an automatic range still running (its end reads as now). `source_ref` names the entity an
  automatic row describes, unique per project and kind. `grafana` is the state of the two-way Grafana sync (22 §21,
  `Ket.Integrations.Annotations`): `%{integration_id => %{"grafana_id", "seen", "dash", "url", "deleted"}}`.
  """
  use Ket.ID.Schema, prefix: "ann"

  @type t :: %__MODULE__{}

  @kinds ~w(manual deploy release flag experiment incident broadcast script_deploy ai_routing infra grafana api)
  @auto_kinds ~w(deploy release flag experiment incident broadcast script_deploy ai_routing infra)
  @sources ~w(member api sdk script cli auto grafana)
  @scopes ~w(project dashboard insight)
  @colors for i <- 1..8, do: "chart-#{i}"
  @default_colors %{
    "manual" => "chart-1",
    "api" => "chart-1",
    "deploy" => "chart-2",
    "release" => "chart-2",
    "flag" => "chart-3",
    "experiment" => "chart-4",
    "incident" => "chart-5",
    "broadcast" => "chart-6",
    "script_deploy" => "chart-7",
    "ai_routing" => "chart-8",
    "infra" => "chart-7",
    "grafana" => "chart-6"
  }
  @max_text 1000
  @max_tags 20
  @tag ~r/\A[^\x00-\x1f"\\]{1,64}\z/u

  schema "annotations" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :scope, :string, default: "project"
    field :scope_id, :string
    field :starts_at, :utc_datetime_usec
    field :ends_at, :utc_datetime_usec
    field :open, :boolean, default: false
    field :text, :string
    field :kind, :string
    field :source, :string
    field :source_ref, :string
    field :tags, Ket.Types.JSON, default: []
    field :color, :string
    field :url, :string
    field :created_by, :string
    field :hidden_at, :utc_datetime_usec
    field :hidden_by, :string
    field :grafana, Ket.Types.JSON, default: %{}
    timestamps()
  end

  def kinds, do: @kinds
  def auto_kinds, do: @auto_kinds
  def sources, do: @sources
  def scopes, do: @scopes
  def colors, do: @colors
  def max_text, do: @max_text
  def max_tags, do: @max_tags

  @doc "`s` as a tag (quotes, backslashes and control characters dropped, at most 64 characters), nil when nothing is left."
  @spec tag(String.t()) :: String.t() | nil
  def tag(s) do
    case s |> String.replace(~r/[\x00-\x1f"\\]/, "") |> String.trim() |> String.slice(0, 64) do
      "" -> nil
      t -> t
    end
  end

  @doc "The color of `kind` when a row has none."
  def default_color(kind), do: Map.get(@default_colors, kind, "chart-1")

  @doc false
  def changeset(a, attrs) do
    a
    |> cast(attrs, [
      :env_id,
      :scope,
      :scope_id,
      :starts_at,
      :ends_at,
      :open,
      :text,
      :kind,
      :source,
      :source_ref,
      :tags,
      :color,
      :url,
      :created_by
    ])
    |> update_change(:text, &String.trim/1)
    |> validate_required([:project_id, :scope, :starts_at, :text, :kind, :source])
    |> validate_length(:text, max: @max_text)
    |> validate_inclusion(:kind, @kinds)
    |> validate_inclusion(:source, @sources)
    |> validate_inclusion(:scope, @scopes)
    |> validate_inclusion(:color, @colors, message: "is one of chart-1..chart-8")
    |> validate_length(:url, max: 2000)
    |> validate_length(:source_ref, max: 200)
    |> validate_scope()
    |> validate_change(:tags, &check_tags/2)
    |> validate_range()
    |> unique_constraint([:project_id, :kind, :source_ref], name: :annotations_source_ref_index)
  end

  defp validate_scope(cs) do
    case {get_field(cs, :scope), get_field(cs, :scope_id)} do
      {"project", nil} -> cs
      {"project", _} -> add_error(cs, :scope_id, "must be empty for scope project")
      {"dashboard", "dsh_" <> _} -> cs
      {"insight", "ins_" <> _} -> cs
      {"dashboard", _} -> add_error(cs, :scope_id, "must be a dsh_ id for scope dashboard")
      {"insight", _} -> add_error(cs, :scope_id, "must be an ins_ id for scope insight")
      _ -> cs
    end
  end

  defp check_tags(:tags, tags) when is_list(tags) do
    cond do
      length(tags) > @max_tags ->
        [tags: "at most #{@max_tags} tags"]

      Enum.all?(tags, &(is_binary(&1) and &1 =~ @tag)) ->
        []

      true ->
        [tags: "tags are 1..64 characters without quotes, backslashes or control characters"]
    end
  end

  defp check_tags(:tags, _), do: [tags: "must be a list of strings"]

  defp validate_range(cs) do
    with %DateTime{} = s <- get_field(cs, :starts_at),
         %DateTime{} = e <- get_field(cs, :ends_at),
         :lt <- DateTime.compare(e, s) do
      add_error(cs, :ends_at, "must not be before starts_at")
    else
      _ -> cs
    end
  end
end
