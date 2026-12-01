defmodule Ket.AI.EvalDataset do
  @moduledoc """
  An eval dataset (`ai_eval_datasets`, `dst_`, 04 §15.3): a project-level slug holding `Ket.AI.EvalItem`s. `origin`
  says where its items came from (`%{"kind" => "huggingface" | "preprocess", ...}`, `Ket.AI.Evals.Datasets`), `job`
  is its last background job (`%{"kind", "status", "done", "total", ...}`).
  """
  use Ket.ID.Schema, prefix: "dst"

  @type t :: %__MODULE__{}

  schema "ai_eval_datasets" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :slug, :string
    field :name, :string
    field :description, :string
    field :item_count, :integer, default: 0
    field :origin, Ket.Types.JSON
    field :job, Ket.Types.JSON
    timestamps()
    field :deleted_at, :utc_datetime_usec
  end
end

defmodule Ket.AI.EvalItem do
  @moduledoc """
  One dataset item (`ai_eval_items`, `dsi_`): `input` `%{"messages" => [%{role, content}], "variables" => %{}}`
  (messages for a model subject, variables for a prompt subject, both allowed), the `expected` output text (or nil),
  free `metadata` and its `source` (`manual`, `csv`, `jsonl`, `huggingface`, `preprocess`).
  """
  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key {:id, Ket.ID.Type, prefix: "dsi", autogenerate: true}
  schema "ai_eval_items" do
    field :dataset_id, Ket.ID.Type, prefix: "dst"
    field :input, Ket.Types.JSON
    field :expected, :string
    field :metadata, Ket.Types.JSON, default: %{}
    field :source, :string
    field :inserted_at, :utc_datetime_usec
  end
end

defmodule Ket.AI.Evaluator do
  @moduledoc """
  An evaluator (`ai_evaluators`, `evl_`, project): `kind` one of `Ket.AI.Evals.Scorer.kinds/0` with its `config`.
  """
  use Ket.ID.Schema, prefix: "evl"

  @type t :: %__MODULE__{}

  schema "ai_evaluators" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :slug, :string
    field :name, :string
    field :kind, :string
    field :config, Ket.Types.JSON, default: %{}
    timestamps()
    field :deleted_at, :utc_datetime_usec
  end
end

defmodule Ket.AI.EvalRun do
  @moduledoc """
  An eval run (`ai_eval_runs`, `evr_`, env): `subjects` (1–4 of `%{"model"}` or `%{"prompt", "label" | "version"}`)
  over a dataset's items, scored by `evaluator_ids`, stopped before `cost_cap_micros` would be passed. `summary`
  is `%{"<subject index>" => %{"<evaluator id>" => %{count, scored, passed, mean}}}`.
  """
  use Ket.ID.Schema, prefix: "evr"

  @type t :: %__MODULE__{}

  @statuses [:queued, :running, :completed, :capped, :canceled, :failed]

  schema "ai_eval_runs" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :dataset_id, Ket.ID.Type, prefix: "dst"
    field :name, :string
    field :subjects, Ket.Types.JSON
    field :evaluator_ids, Ket.Types.JSON
    field :params, Ket.Types.JSON, default: %{}
    field :cost_cap_micros, :integer
    field :max_items, :integer
    field :status, Ecto.Enum, values: @statuses, default: :queued
    field :items_total, :integer, default: 0
    field :items_done, :integer, default: 0
    field :cost_micros, :integer, default: 0
    field :summary, Ket.Types.JSON, default: %{}
    field :error, :string
    field :created_by, :string
    field :started_at, :utc_datetime_usec
    field :finished_at, :utc_datetime_usec
    timestamps()
  end
end

defmodule Ket.AI.OnlineEval do
  @moduledoc """
  An online eval (`ai_online_evals`, `evo_`, env): `sample_rate` (0..1) of the environment's served chat requests
  (whose requested model or alias is in `models`, empty = all) scored asynchronously by `evaluator_ids`.
  """
  use Ket.ID.Schema, prefix: "evo"

  @type t :: %__MODULE__{}

  schema "ai_online_evals" do
    field :env_id, Ket.ID.Type, prefix: "env"
    field :name, :string
    field :evaluator_ids, Ket.Types.JSON
    field :sample_rate, :float
    field :models, Ket.Types.JSON, default: []
    field :enabled, :boolean, default: true
    timestamps()
  end
end
