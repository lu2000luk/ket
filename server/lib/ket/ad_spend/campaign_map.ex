defmodule Ket.AdSpend.CampaignMap do
  @moduledoc """
  A manual campaign map (`ad_campaign_maps`, `acm_`, 22 §10.2): spend rows matching the spend selector (`source_id`,
  `platform`, `campaign_id`, `campaign_pattern`) meet the touchpoints matching the touch selector (`utm_source`,
  `utm_medium`, `utm_campaign`, `utm_id`). Every set field of a selector must match, each selector has at least one,
  patterns are `*` globs (case-insensitive). The first map (oldest) wins; `Ket.AdSpend.Mapping` applies them.
  """
  use Ket.ID.Schema, prefix: "acm"

  @type t :: %__MODULE__{}

  @fields ~w(name source_id platform campaign_id campaign_pattern utm_source utm_medium utm_campaign utm_id enabled)a

  schema "ad_campaign_maps" do
    field :org_id, Ket.ID.Type, prefix: "org"
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :name, :string
    field :source_id, Ket.ID.Type, prefix: "ads"
    field :platform, :string
    field :campaign_id, :string
    field :campaign_pattern, :string
    field :utm_source, :string
    field :utm_medium, :string
    field :utm_campaign, :string
    field :utm_id, :string
    field :enabled, :boolean, default: true
    field :created_by, :string
    timestamps()
  end

  @doc "The settable fields."
  def fields, do: @fields

  @doc false
  def changeset(m, attrs) do
    m
    |> cast(attrs, @fields)
    |> validate_length(:name, max: 120)
    |> validate_format(:platform, ~r/\A[a-z0-9][a-z0-9_\-]{0,39}\z/,
      message: "must be a lowercase label such as google_ads"
    )
    |> validate_length(:campaign_id, max: 200)
    |> validate_length(:campaign_pattern, max: 200)
    |> validate_length(:utm_source, max: 200)
    |> validate_length(:utm_medium, max: 200)
    |> validate_length(:utm_campaign, max: 200)
    |> validate_length(:utm_id, max: 200)
    |> selector(~w(source_id platform campaign_id campaign_pattern)a, "spend")
    |> selector(~w(utm_source utm_medium utm_campaign utm_id)a, "touch")
  end

  defp selector(cs, fields, what) do
    if Enum.any?(fields, &(get_field(cs, &1) not in [nil, ""])),
      do: cs,
      else:
        add_error(
          cs,
          hd(fields),
          "a #{what} selector needs at least one of #{Enum.join(fields, ", ")}"
        )
  end
end
