defmodule Ket.Feedback.Survey do
  @moduledoc """
  A survey definition (06 §3.5, `surveys`): project scoped, `key` unique per project, `questions` the validated
  question list (`Ket.Feedback.Surveys.validate_questions/1`, string keys). Per-environment state is
  `Ket.Feedback.SurveyState`. `ui` (19 §9.2) names its UI Kit template and input kit (`%{"template" => uik_…,
  "kit" => uik_…}`), nil for the env's bindings. `external` (14 §10.1): the form a survey imports from a form platform
  (`Ket.Feedback.Imports`), nil for a native survey.
  """
  use Ecto.Schema

  @primary_key {:id, Ket.ID.Type, prefix: "srv", autogenerate: true}
  @timestamps_opts [type: :utc_datetime_usec]
  @type t :: %__MODULE__{}

  schema "surveys" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :key, :string
    field :name, :string
    field :description, :string
    field :questions, Ket.Types.JSON, default: []
    field :ui, Ket.Types.JSON
    field :external, Ket.Types.JSON
    field :archived_at, :utc_datetime_usec
    timestamps()
  end
end

defmodule Ket.Feedback.SurveyState do
  @moduledoc """
  A survey's state in one environment (`survey_states`): `status` (draft, active, paused, completed), `targeting`
  (`%{"when" => KEX | nil, "percentage" => 0..100}`) and an optional `starts_at` / `ends_at` window.
  """
  use Ecto.Schema

  @primary_key false
  @timestamps_opts [type: :utc_datetime_usec]
  @type t :: %__MODULE__{}

  schema "survey_states" do
    field :env_id, Ket.ID.Type, prefix: "env", primary_key: true
    field :survey_id, Ket.ID.Type, prefix: "srv", primary_key: true
    field :status, :string, default: "draft"
    field :targeting, Ket.Types.JSON, default: %{}
    field :starts_at, :utc_datetime_usec
    field :ends_at, :utc_datetime_usec
    timestamps()
  end

  @statuses ~w(draft active paused completed)

  @doc "The survey statuses."
  def statuses, do: @statuses
end
