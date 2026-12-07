defmodule Ket.Messaging.Journey do
  @moduledoc """
  A journey (`journeys`, `jrn_`, env level, 05 §2.3, §11.1): its `draft` graph (edited with `journeys.update_draft`,
  `draft_rev` counts the edits for optimistic concurrency), its `status` (`draft`, `live`, `paused`, `archived`) and
  the `live_version` new enrollments use (`Ket.Messaging.JourneyVersion`).
  """
  use Ket.ID.Schema, prefix: "jrn"

  @type t :: %__MODULE__{}

  @key ~r/\A[a-z0-9][a-z0-9_.-]{0,63}\z/

  schema "journeys" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :key, :string
    field :name, :string
    field :description, :string
    field :kind, :string, default: "triggered"
    field :status, :string, default: "draft"
    field :live_version, :integer
    field :draft, Ket.Types.JSON, default: %{}
    field :draft_rev, :integer, default: 1
    field :deleted_at, :utc_datetime_usec
    # broadcasts (#118, `Ket.Messaging.Broadcasts`): the schedule and the latest run
    field :next_run_at, :utc_datetime_usec
    field :run_seq, :integer, default: 0
    field :cancelled_run, :integer, default: 0
    field :last_run, Ket.Types.JSON
    timestamps()
  end

  @doc "Casts and validates `attrs` (the key is fixed after creation)."
  def changeset(j, attrs) do
    fixed = if j.id, do: [], else: [:key]

    j
    |> cast(attrs, fixed ++ [:name, :description, :kind, :draft])
    |> validate_required([:key, :name, :kind, :draft])
    |> validate_format(:key, @key, message: "lowercase letters, digits, _ . - (≤ 64)")
    |> validate_length(:name, min: 1, max: 200)
    |> validate_length(:description, max: 2000)
    |> validate_inclusion(:kind, ~w(triggered broadcast))
    |> unique_constraint(:key, name: :journeys_env_id_key_index)
  end
end

defmodule Ket.Messaging.JourneyVersion do
  @moduledoc """
  A frozen journey graph (`journey_versions`, 05 §2.3): `graph` as published and `compiled` (`Ket.Messaging.Journeys.Graph`:
  normalized nodes, KEX loaded per use, stored templates pinned to versions, the event names the trigger intake
  watches). Versions ≥ 1 are publishes; negative versions are test-mode snapshots of the draft (`journeys.test`).
  """
  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key false
  schema "journey_versions" do
    field :journey_id, Ket.ID.Type, prefix: "jrn", primary_key: true
    field :version, :integer, primary_key: true
    field :graph, Ket.Types.JSON
    field :compiled, Ket.Types.JSON
    field :published_by, :string
    field :inserted_at, :utc_datetime_usec
  end
end

defmodule Ket.Messaging.Enrollment do
  @moduledoc """
  One user in one journey version (`journey_enrollments`, `enr_`, 05 §2.3, §11.2): the current `node` and
  `step_seq` (the CAS every step job, event match and exit compares), `state` (`active`, `waiting`, `completed`,
  `exited`, `failed`), what it waits for (`waiting_for`: an event name, or `$resume` while its journey is paused),
  `vars` (trigger props, split arms, set values; ≤ 16 KB), the trigger or last matched `event`, and in test mode the
  member's address and the per-node `trace`.
  """
  use Ket.ID.Schema, prefix: "enr"

  @type t :: %__MODULE__{}

  schema "journey_enrollments" do
    field :env_id, Ket.ID.Type, prefix: "env"
    field :journey_id, Ket.ID.Type, prefix: "jrn"
    field :version, :integer
    field :user_id, Ket.ID.Type, prefix: "usr"
    field :app_user_id, :string
    field :node, :string
    field :step_seq, :integer, default: 0
    field :state, :string, default: "active"
    field :waiting_for, :string
    field :next_at, :utc_datetime_usec
    field :vars, Ket.Types.JSON, default: %{}
    field :event, Ket.Types.JSON
    field :goal_reached_at, :utc_datetime_usec
    field :test, :boolean, default: false
    field :test_to, :string
    field :trace, Ket.Types.JSON
    timestamps()
  end
end

defmodule Ket.Messaging.JourneyNodeCount do
  @moduledoc false
  # per-node counters of a journey version (as built, 05 §11.2 observability): `port` is "" for a node's entries,
  # else the port taken; `status` ok | error; `shard` 0..7 spreads a busy node over rows
  use Ecto.Schema

  @primary_key false
  schema "journey_node_counts" do
    field :journey_id, Ket.ID.Type, prefix: "jrn", primary_key: true
    field :version, :integer, primary_key: true
    field :node, :string, primary_key: true
    field :port, :string, primary_key: true
    field :status, :string, primary_key: true
    field :shard, :integer, primary_key: true
    field :count, :integer, default: 0
  end
end
