defmodule Ket.Ops.Metrics.Fields do
  @moduledoc false
  alias Ket.Ops.Experiments.Metric
  alias OpenApiSpex.Schema

  @doc false
  def properties,
    do: %{
      name: %Schema{type: :string, minLength: 1, maxLength: 200},
      description: %Schema{type: :string, maxLength: 2000},
      kind: %Schema{type: :string, enum: ~w(conversion mean ratio funnel quantile)},
      definition: Metric.definition_schema(),
      direction: %Schema{
        type: :string,
        enum: ~w(increase decrease),
        description: "which way is better (decrease: latency, cost, churn)"
      },
      winsorize_pct: %Schema{
        type: :number,
        minimum: 0.5,
        maximum: 1,
        exclusiveMinimum: true,
        exclusiveMaximum: true,
        description: "cap per-unit values at this quantile (e.g. 0.99)"
      }
    }
end

defmodule Ket.Ops.Metrics.Create do
  @moduledoc "Op `metrics.create` (05 §8.2, §16)."

  alias Ket.Ops.Experiments.Metric
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Metrics.Fields

    OpenApiSpex.schema(%{
      title: "MetricsCreateInput",
      type: :object,
      properties:
        Map.merge(Fields.properties(), %{
          project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
          key: %Schema{
            type: :string,
            minLength: 1,
            maxLength: 64,
            description: "a-z, 0-9, _ and -"
          }
        }),
      required: [:project_id, :key, :name, :kind, :definition],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "metrics.create",
    summary: "Create an experiment metric",
    description: """
    Creates a metric experiments measure (05 §8.2): conversion (did the unit do an event), mean (count, sum or
    per-unit average of a property), ratio (Σnumerator / Σdenominator, delta method), funnel (completed ordered
    steps within a window) or quantile (e.g. p90 of per-unit revenue). Values count in a window after each unit's
    first exposure; `direction` says whether up or down is better, `winsorize_pct` caps outliers. Experiments
    reference metrics as primary, secondary or guardrail.
    """,
    permission: "experiments:write",
    scope: :project,
    input: Input,
    output: Metric,
    http: {:post, "/api/v1/projects/:project_id/metrics"},
    risk: :write,
    toolset: :experiments,
    undo: {:inverse, "metrics.delete"},
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          key: "purchase",
          name: "Purchase rate",
          kind: "conversion",
          definition: %{event: "purchase"}
        },
        output: Metric.example(),
        note: "a conversion metric"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs = input |> Ket.Op.params() |> Map.delete(:project_id)

    with {:ok, m} <- Ket.Experiments.create_metric(opts[:target].project_id, attrs),
         do: {:ok, Metric.render(m), %{key: [nil, m.key], definition: [nil, m.definition]}}
  end
end

defmodule Ket.Ops.Metrics.Update do
  @moduledoc "Op `metrics.update` (05 §8.2, §16)."

  alias Ket.Ops.Experiments.Metric

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Experiments.Metric
    alias Ket.Ops.Metrics.Fields

    OpenApiSpex.schema(%{
      title: "MetricsUpdateInput",
      type: :object,
      properties: Map.merge(Fields.properties(), Metric.ref_properties()),
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "metrics.update",
    summary: "Update an experiment metric",
    description: """
    Changes a metric's name, description, kind and definition, direction or winsorization (the key is fixed);
    fields not passed are kept. A new kind needs a definition of that kind. Running experiments use the new
    definition from their next analysis.
    """,
    permission: "experiments:write",
    scope: :project,
    input: Input,
    output: Metric,
    http: {:patch, "/api/v1/projects/:project_id/metrics/:id"},
    risk: :write,
    toolset: :experiments,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          id: "purchase",
          definition: %{event: "purchase", window_hours: 168}
        },
        output: Metric.example(),
        note: "change the window"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs = input |> Ket.Op.params() |> Map.drop([:project_id, :id])
    pid = opts[:target].project_id

    with {:ok, old} <- Ket.Experiments.get_metric(pid, input.id),
         {:ok, m} <- Ket.Experiments.update_metric(pid, input.id, attrs),
         do: {:ok, Metric.render(m), changes(attrs, old, m)}
  end

  # every changed field (direction flips verdicts, winsorize_pct changes means), not only definition and name
  defp changes(attrs, old, m) do
    for k <- Map.keys(attrs),
        Map.get(old, k) != Map.get(m, k),
        into: %{},
        do: {k, [Map.get(old, k), Map.get(m, k)]}
  end
end

defmodule Ket.Ops.Metrics.Delete do
  @moduledoc "Op `metrics.delete` (05 §8.2, §16)."

  alias Ket.Ops.Experiments.Metric

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Experiments.Metric

    OpenApiSpex.schema(%{
      title: "MetricsDeleteInput",
      type: :object,
      properties: Metric.ref_properties(),
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "metrics.delete",
    summary: "Delete an experiment metric",
    description: """
    Deletes a metric. Refused (conflict, listing them) while a draft, running or stopped experiment uses it;
    concluded and archived experiments keep their stored results. The key can be reused afterwards.
    """,
    permission: "experiments:write",
    scope: :project,
    input: Input,
    output: Metric,
    http: {:delete, "/api/v1/projects/:project_id/metrics/:id"},
    risk: :destructive,
    confirm: :destructive,
    toolset: :experiments,
    undo: :soft_delete,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q", id: "purchase"},
        output: Metric.example(),
        note: "delete"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, m} <- Ket.Experiments.delete_metric(opts[:target].project_id, input.id),
         do: {:ok, Metric.render(m), %{deleted_at: [nil, m.deleted_at]}}
  end
end

defmodule Ket.Ops.Metrics.Get do
  @moduledoc "Op `metrics.get` (05 §8.2, §16)."

  alias Ket.Ops.Experiments.Metric

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Experiments.Metric

    OpenApiSpex.schema(%{
      title: "MetricsGetInput",
      type: :object,
      properties: Metric.ref_properties(),
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "metrics.get",
    summary: "Get an experiment metric",
    description: "Returns a metric (by `met_` id or key) with its normalized definition.",
    permission: "experiments:read",
    scope: :project,
    input: Input,
    output: Metric,
    http: {:get, "/api/v1/projects/:project_id/metrics/:id"},
    risk: :read,
    toolset: :experiments,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q", id: "purchase"},
        output: Metric.example(),
        note: "by key"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, m} <- Ket.Experiments.get_metric(opts[:target].project_id, input.id),
         do: {:ok, Metric.render(m)}
  end
end

defmodule Ket.Ops.Metrics.List do
  @moduledoc "Op `metrics.list` (05 §8.2, §16)."

  alias Ket.Ops.Experiments.Metric
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "MetricsListInput",
      type: :object,
      properties:
        Map.put(Page.input(), :project_id, %Schema{
          type: :string,
          description: "Project id (`prj_...`)"
        }),
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Experiments.Metric
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "MetricsListOutput",
      type: :object,
      properties: %{metrics: %Schema{type: :array, items: Metric}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "metrics.list",
    summary: "List experiment metrics",
    description: """
    Lists the project's experiment metrics, oldest first, `limit` per page (default 50); pass `next` as `after`
    for the following page.
    """,
    permission: "experiments:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/metrics"},
    risk: :read,
    toolset: :experiments,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q"},
        output: %{metrics: [Metric.example()], next: nil},
        note: "all metrics"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {ms, next}} <-
           Ket.Experiments.page_metrics(opts[:target].project_id, Page.opts(input)),
         do: {:ok, %{metrics: Enum.map(ms, &Metric.render/1), next: next}}
  end
end
