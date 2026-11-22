defmodule Ket.AI.ModelAlias do
  @moduledoc """
  An alias definition (`ai_model_aliases`, `mdl_`, 04 §6.2): project-level `slug`, `kind` (§24.1), descriptions,
  `requires` capabilities, `default_params` and `tags`. Its per-environment targets are `Ket.AI.AliasMapping`.
  """
  use Ket.ID.Schema, prefix: "mdl"
  alias Ket.AI.Adapter

  @type t :: %__MODULE__{}

  schema "ai_model_aliases" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :slug, :string
    field :kind, Ecto.Enum, values: Adapter.kinds(), default: :chat
    field :description, :string
    field :usage_description, :string
    field :requires, Ket.Types.JSON, default: []
    field :default_params, Ket.Types.JSON, default: %{}
    field :tags, Ket.Types.JSON, default: []
    timestamps()
    field :deleted_at, :utc_datetime_usec
  end
end

defmodule Ket.AI.AliasMapping do
  @moduledoc """
  The env mapping of an alias (`ai_alias_env_mappings`, 04 §6.2): `targets` (string-keyed maps `provider_id`,
  `upstream_model`, `weight`, `priority`, `params_override`, `max_rpm`, `forward_provider_prefs`), `strategy`,
  `retry`, `total_timeout_ms`, `sticky`, `response_cache` and the client-abort action (`on_client_abort` plus an
  optional KEX `on_client_abort_when`, §3.6).
  """
  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key false
  schema "ai_alias_env_mappings" do
    field :alias_id, Ket.ID.Type, prefix: "mdl", primary_key: true
    field :env_id, Ket.ID.Type, prefix: "env", primary_key: true
    field :targets, Ket.Types.JSON, default: []

    field :strategy, Ecto.Enum,
      values: [:priority_weighted, :lowest_cost, :lowest_latency, :balanced],
      default: :priority_weighted

    field :retry, Ket.Types.JSON, default: %{}
    field :total_timeout_ms, :integer, default: 600_000
    field :sticky, :boolean, default: true
    field :response_cache, Ket.Types.JSON, default: %{}
    field :on_client_abort, Ecto.Enum, values: [:cancel, :drain], default: :cancel
    field :on_client_abort_when, :string
    field :updated_at, :utc_datetime_usec
  end
end

defmodule Ket.AI.CatalogOverride do
  @moduledoc "A project's catalog override for one `(provider, upstream_model)` (`ai_catalog_overrides`, 04 §6.1)."
  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key false
  schema "ai_catalog_overrides" do
    field :project_id, Ket.ID.Type, prefix: "prj", primary_key: true
    field :provider_id, Ket.ID.Type, prefix: "prv", primary_key: true
    field :upstream_model, :string, primary_key: true
    field :data, Ket.Types.JSON, default: %{}
    field :updated_at, :utc_datetime_usec
  end
end

defmodule Ket.AI.CatalogEntry do
  @moduledoc """
  One synced catalog version (`ai_catalog_entries`, 04 §6.1): `source` (a preset id, e.g. `openrouter`), the model,
  `effective_from` and the normalized `data`. A sync inserts a row only when a model's data changed, so prices are
  exact at any past time; `data.removed = true` marks a model the source stopped listing.
  """
  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key false
  schema "ai_catalog_entries" do
    field :source, :string, primary_key: true
    field :upstream_model, :string, primary_key: true
    field :effective_from, :utc_datetime_usec, primary_key: true
    field :data, Ket.Types.JSON, default: %{}
    field :inserted_at, :utc_datetime_usec
  end
end
