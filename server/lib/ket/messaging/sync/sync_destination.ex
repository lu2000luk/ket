defmodule Ket.Messaging.Sync.SyncDestination do
  @moduledoc """
  A connected CRM or signed webhook of an environment (`sync_destinations`, `sdn_`, 05 §2.3, §14.3). `config` is
  checked by the kind's adapter (`Ket.Messaging.Sync.Destination`); the credentials live sealed in `secret_ct`
  (`Ket.Vault`, AAD `"sync-destination:" <> id`) and are never returned.
  """
  use Ket.ID.Schema, prefix: "sdn"

  @type t :: %__MODULE__{}

  @kinds [:webhook, :hubspot, :salesforce, :intercom, :twenty]

  @derive {Inspect, except: [:secret_ct]}
  schema "sync_destinations" do
    field :env_id, Ket.ID.Type, prefix: "env"
    field :name, :string
    field :kind, Ecto.Enum, values: @kinds
    field :config, Ket.Types.JSON
    field :secret_ct, :binary, redact: true
    field :verified_at, :utc_datetime_usec
    field :deleted_at, :utc_datetime_usec
    timestamps()
  end

  @doc "The destination kinds (R-28: exactly these five)."
  def kinds, do: @kinds

  @doc false
  def changeset(d, attrs) do
    d
    |> cast(attrs, [:name, :kind, :config])
    |> validate_required([:name, :kind, :config])
    |> validate_length(:name, min: 1, max: 100)
    |> unique_constraint(:name, name: :sync_destinations_env_id_name_index)
  end
end

defmodule Ket.Messaging.Sync.AudienceSync do
  @moduledoc """
  One cohort (and a set of person properties) synced to one destination (`audience_syncs`, `asy_`, 05 §2.3,
  §14.3). Kind `crm` is v1 (R-28); `ad_audience` is later (OD-52) and refused on create.

    * `membership`: `%{"mode" => "property" | "list" | "tag", "name" => ...}`, how membership is written remotely;
    * `properties`: `[%{"from" => person property, "to" => remote field}]`;
    * `match_on`: `email` (the `$email` or `email` person property) or `app_user_id`;
    * `on_exit`: `unset` (default), `delete` (only records Ket created) or `keep`;
    * `status`: `active`, `paused` or `failing` (3 runs in a row with only failures, `failure_streak`).
  """
  use Ket.ID.Schema, prefix: "asy"

  @type t :: %__MODULE__{}

  @schedules [:every_15m, :every_1h, :every_6h, :daily, :manual]
  @max_properties 18

  schema "audience_syncs" do
    field :env_id, Ket.ID.Type, prefix: "env"
    field :destination_id, Ket.ID.Type, prefix: "sdn"
    field :kind, Ecto.Enum, values: [:crm, :ad_audience], default: :crm
    field :cohort_id, Ket.ID.Type, prefix: "coh"
    field :membership, Ket.Types.JSON
    field :properties, Ket.Types.JSON, default: []
    field :match_on, Ecto.Enum, values: [:email, :app_user_id], default: :email
    field :on_exit, Ecto.Enum, values: [:unset, :delete, :keep], default: :unset
    field :destination_ref, :string
    field :schedule, Ecto.Enum, values: @schedules, default: :every_1h
    field :status, Ecto.Enum, values: [:active, :paused, :failing], default: :active
    field :failure_streak, :integer, default: 0
    field :last_synced_at, :utc_datetime_usec
    field :last_result, Ket.Types.JSON
    field :deleted_at, :utc_datetime_usec
    timestamps()
  end

  @doc "The schedules."
  def schedules, do: @schedules

  @doc "At most this many mapped properties (the cohort export reads 20 keys, two are the email match keys)."
  def max_properties, do: @max_properties

  @doc "The interval of a schedule in seconds (nil for `manual`)."
  def interval(:every_15m), do: 900
  def interval(:every_1h), do: 3_600
  def interval(:every_6h), do: 21_600
  def interval(:daily), do: 86_400
  def interval(:manual), do: nil

  # a remote field or list name: printable, no control characters
  @name ~r/\A[^\x00-\x1f\x7f]{1,100}\z/u

  @doc false
  def changeset(s, attrs) do
    s
    |> cast(attrs, [:cohort_id, :membership, :properties, :match_on, :on_exit, :schedule])
    |> validate_required([:cohort_id, :membership])
    |> validate_change(:membership, fn :membership, m -> check_membership(m) end)
    |> validate_change(:properties, fn :properties, p -> check_properties(p) end)
  end

  defp check_membership(%{"mode" => mode, "name" => name} = m)
       when mode in ["property", "list", "tag"] and is_binary(name) and map_size(m) == 2 do
    if Regex.match?(@name, name), do: [], else: [membership: "name: 1..100 printable characters"]
  end

  defp check_membership(_m),
    do: [membership: ~s(must be {"mode": "property" | "list" | "tag", "name": "..."})]

  defp check_properties(p) when is_list(p) and length(p) <= @max_properties do
    valid? =
      Enum.all?(p, fn
        %{"from" => f, "to" => t} = x when is_binary(f) and is_binary(t) and map_size(x) == 2 ->
          byte_size(f) in 1..200 and Regex.match?(@name, t)

        _ ->
          false
      end)

    cond do
      not valid? ->
        [properties: ~s(each entry is {"from": person property, "to": remote field})]

      length(Enum.uniq_by(p, & &1["to"])) != length(p) ->
        [properties: "remote fields must be unique"]

      true ->
        []
    end
  end

  defp check_properties(_p),
    do: [properties: "a list of at most #{@max_properties} mappings"]
end

defmodule Ket.Messaging.Sync.Member do
  @moduledoc """
  The last synced state of one user in one sync (`audience_sync_members`, 05 §14.3 step 2): `id_hash` (hex of the
  match value's SHA-256), `props_hash` (match and synced values), the remote record id (`remote_id`; for the
  webhook destination the match value itself, which the receiver keys on), whether Ket created the remote record
  (`ket_created`, so `on_exit: delete` never deletes records it did not create) and `dsr` (a data subject request
  erased the user: removed remotely on the next run, then forgotten).
  """
  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key false
  schema "audience_sync_members" do
    field :sync_id, Ket.ID.Type, prefix: "asy", primary_key: true
    field :user_id, Ket.ID.Type, prefix: "usr", primary_key: true
    field :env_id, Ket.ID.Type, prefix: "env"
    field :id_hash, :string
    field :props_hash, :integer
    field :remote_id, :string
    field :ket_created, :boolean, default: false
    field :dsr, :boolean, default: false
    field :updated_at, :utc_datetime_usec
  end

  @doc false
  # 06 §5.6.2 data classes (DSR coverage: app:audience_sync_members)
  def __data_classes__, do: %{user_id: [:identifier], remote_id: [:identifier]}
end
