defmodule Ket.Krm.Monitor do
  @moduledoc """
  A KRM monitor (`krm_monitors`, `krm_`, 26 §9.1): one named resource monitor agent of an environment. The admin
  sets `name`, `description`, the ordered `profile_ids`, `overrides` (a partial config, level 4 of 26 §5.2, which
  also holds `lock`), `enabled` and `offline_after_s`. The agent API writes the rest: `state`, `last_seen_at`
  (flushed from `Ket.Krm.Presence`), what the hello reported (`agent_version`, `protocol`, `os`, `arch`,
  `hostname`, `machine_id_hash`, `boot_id`, `local_overrides`, `available` collectors), the acked config
  (`applied_version`, `config_error`, `overrides_report`) and the status (`collectors`, `buffer`, `inventory`,
  `clock_skew_ms`). `labels` is the effective `labels` of the current config version (for filters).

  Platform monitors (27 §6.2, #564) have no agent: `platform` (`railway`; null for agents), `platform_ref` (the
  platform's ids, names, status and when it was last present) and `group_key` (`railway:<service id>`) are written
  by the platform's poller (`Ket.Railway.Monitors`), and their state follows the platform, `retired` included.
  """
  use Ket.ID.Schema, prefix: "krm"

  @type t :: %__MODULE__{}

  @states ~w(pending online degraded offline disabled retired)
  # 26 §5.1: unique per env; `ket@<host>` for self-monitors (26 §10.1)
  @name ~r/\A(ket@)?[a-z0-9][a-z0-9._-]{0,62}\z/

  schema "krm_monitors" do
    field :org_id, Ket.ID.Type, prefix: "org"
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :name, :string
    field :description, :string
    field :profile_ids, Ket.Types.JSON, default: []
    field :overrides, Ket.Types.JSON, default: %{}
    field :labels, Ket.Types.JSON, default: %{}
    field :enabled, :boolean, default: true
    field :transport_hint, :string
    field :offline_after_s, :integer
    field :state, :string, default: "pending"
    field :state_reason, :string
    field :state_changed_at, :utc_datetime_usec
    field :last_seen_at, :utc_datetime_usec
    field :agent_version, :string
    field :protocol, :integer
    field :os, :string
    field :arch, :string
    field :hostname, :string
    field :machine_id_hash, :string
    field :boot_id, :string
    field :machine_changed_at, :utc_datetime_usec
    field :config_version_id, Ket.ID.Type, prefix: "krv"
    field :config_version, :integer, default: 0
    field :applied_version_id, Ket.ID.Type, prefix: "krv"
    field :applied_version, :integer
    field :config_error, :string
    field :local_overrides, Ket.Types.JSON, default: %{}
    field :overrides_report, Ket.Types.JSON, default: %{}
    field :collectors, Ket.Types.JSON, default: %{}
    field :available, Ket.Types.JSON, default: []
    field :buffer, Ket.Types.JSON, default: %{}
    field :buffer_bytes, :integer, default: 0
    field :dropped_total, :integer, default: 0
    field :clock_skew_ms, :integer
    field :inventory, Ket.Types.JSON, default: %{}
    field :last_seq, :integer, default: 0
    field :self, :boolean, default: false
    field :platform, :string
    field :platform_ref, Ket.Types.JSON, default: %{}
    field :group_key, :string
    field :created_by, :string
    timestamps()
  end

  @doc "The states (26 §9.1)."
  def states, do: @states

  @doc "The name rule (26 §5.1)."
  def name_format, do: @name

  @doc false
  def changeset(m, attrs) do
    m
    |> cast(attrs, [
      :name,
      :description,
      :profile_ids,
      :overrides,
      :enabled,
      :transport_hint,
      :offline_after_s
    ])
    |> validate_required([:name])
    |> validate_format(:name, @name,
      message: "must start with a-z or 0-9 and use a-z, 0-9, ., _ and - (at most 63)"
    )
    |> validate_length(:description, max: 2000)
    |> validate_number(:offline_after_s,
      greater_than_or_equal_to: 30,
      less_than_or_equal_to: 86_400
    )
    |> validate_change(:profile_ids, fn :profile_ids, ids ->
      if is_list(ids) and length(ids) <= 50 and Enum.all?(ids, &is_binary/1) and
           length(Enum.uniq(ids)) == length(ids),
         do: [],
         else: [profile_ids: "must be a list of distinct profile ids (at most 50)"]
    end)
    |> validate_change(:overrides, fn :overrides, o ->
      if is_map(o), do: [], else: [overrides: "must be an object"]
    end)
    |> unique_constraint([:env_id, :name])
  end
end
