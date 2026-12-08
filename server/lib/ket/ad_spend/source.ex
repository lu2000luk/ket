defmodule Ket.AdSpend.Source do
  @moduledoc """
  A spend source (`ad_spend_sources`, `ads_`, 22 §9.1): where one environment's ad spend comes from. `kind`
  `integration` (an ad spend install of `Ket.Integrations`, its `accounts` and pinned `api_version`), `upload`
  (files through `ad_spend.upload`), `sheet` (an HTTPS CSV/XLSX `url` fetched on the schedule), `script` (a
  script's cron `job` writes through `utils.adSpend.upsert`), `object_store` (files under a bucket prefix, `file`,
  with `credentials_enc`) and `table` (an analytics table or view the SQL editor reads, `table_ref`). Rows land in
  the analytics table `ad_spend` (`Ket.AdSpend.Store`). `script_state_enc` and `credentials_enc` are `Ket.Vault`
  envelopes, never returned.
  """
  use Ket.ID.Schema, prefix: "ads"

  @type t :: %__MODULE__{}

  @kinds ~w(integration upload sheet object_store table script)
  @levels ~w(campaign ad_group ad)
  @statuses ~w(new ok degraded failing)
  @name ~r/\A[a-z0-9][a-z0-9_\-]{0,62}\z/
  @platform ~r/\A[a-z0-9][a-z0-9_\-]{0,39}\z/

  @derive {Inspect, except: [:script_state_enc, :credentials_enc]}
  schema "ad_spend_sources" do
    field :org_id, Ket.ID.Type, prefix: "org"
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :name, :string
    field :kind, :string
    field :integration_id, Ket.ID.Type, prefix: "int"
    field :platform, :string
    field :accounts, Ket.Types.JSON, default: []
    field :level, :string, default: "campaign"
    field :restatement_days, :integer, default: 7
    field :schedule_hours, :integer, default: 6
    field :api_version, :string
    field :conversions, Ket.Types.JSON, default: %{}
    field :column_map, Ket.Types.JSON, default: %{}
    field :currency, :string
    field :url, :string
    field :script, :string
    field :job, :string
    field :template, :string
    field :file, Ket.Types.JSON
    field :table_ref, Ket.Types.JSON
    field :script_state_enc, :binary, redact: true
    field :kid, :string
    field :credentials_enc, :binary, redact: true
    field :credentials_kid, :string
    field :status, :string, default: "new"
    field :status_reason, :string
    field :failures, :integer, default: 0
    field :enabled, :boolean, default: true
    field :last_synced_day, :date
    field :cursor, Ket.Types.JSON, default: %{}
    field :last_sync_at, :utc_datetime_usec
    field :last_success_at, :utc_datetime_usec
    field :last_error, :string
    field :next_sync_at, :utc_datetime_usec
    field :created_by, :string
    timestamps()
  end

  @doc "The kinds."
  def kinds, do: @kinds
  @doc "The levels."
  def levels, do: @levels
  @doc "The statuses."
  def statuses, do: @statuses

  @fields ~w(name platform accounts level restatement_days schedule_hours conversions column_map currency url
    script job template enabled)a

  @doc false
  def changeset(s, attrs) do
    s
    |> cast(attrs, @fields)
    |> validate_required([:name, :kind, :platform])
    |> validate_format(:name, @name,
      message: "must start with a-z or 0-9 and use a-z, 0-9, _ and - (at most 63)"
    )
    |> validate_format(:platform, @platform,
      message: "must be a lowercase label such as google_ads or tiktok_ads"
    )
    |> validate_inclusion(:kind, @kinds)
    |> validate_inclusion(:level, @levels)
    |> validate_number(:restatement_days, greater_than_or_equal_to: 0, less_than_or_equal_to: 28)
    |> validate_number(:schedule_hours, greater_than_or_equal_to: 1, less_than_or_equal_to: 168)
    |> update_change(:currency, &String.upcase/1)
    |> validate_format(:currency, ~r/\A[A-Z]{3}\z/, message: "must be an ISO 4217 code")
    |> validate_change(:accounts, fn :accounts, a ->
      if is_list(a) and length(a) <= 100 and
           Enum.all?(a, &(is_binary(&1) and byte_size(&1) <= 64)),
         do: [],
         else: [accounts: "must be a list of at most 100 account ids"]
    end)
    |> validate_change(:url, fn :url, u ->
      case URI.parse(u) do
        %URI{scheme: s, host: h} when s in ["https", "http"] and is_binary(h) and h != "" -> []
        _ -> [url: "must be an http(s) URL"]
      end
    end)
    |> validate_length(:url, max: 2048)
    |> validate_length(:script, max: 300)
    |> validate_length(:job, max: 200)
    |> unique_constraint(:name,
      name: :ad_spend_sources_env_id_name_index,
      message: "a spend source with this name exists in this environment"
    )
  end
end
