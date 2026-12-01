defmodule Ket.Ops.Experiments.Fields do
  @moduledoc false
  alias Ket.Ops.Experiments.Experiment
  alias OpenApiSpex.Schema

  @metric_list %Schema{type: :array, items: %Schema{type: :string}, maxItems: 20}

  @doc false
  def editable,
    do: %{
      name: %Schema{type: :string, minLength: 1, maxLength: 200},
      hypothesis: %Schema{type: :string, maxLength: 4000},
      rule_id: %Schema{
        type: :string,
        description: "the flag rule (in this env) whose split assigns the variants"
      },
      control_variant: %Schema{
        type: :string,
        description:
          "baseline variant (default: the off variant when in the split, else the first)"
      },
      primary_metric: %Schema{type: :string, description: "`met_` id or key"},
      secondary_metrics: %{@metric_list | description: "ids or keys (exploratory, BH-corrected)"},
      guardrail_metrics: %{@metric_list | description: "ids or keys (one-sided harm tests)"},
      layer: %Schema{type: :string, description: "`lyr_` id or key of a layer of this env"},
      layer_range: %Schema{
        type: :array,
        items: %Schema{type: :integer, minimum: 0, maximum: 100_000},
        minItems: 2,
        maxItems: 2,
        description:
          "[start, end) of the layer bucket, disjoint from the layer's other experiments"
      },
      holdout_opt_out: %Schema{type: :boolean, description: "ignore the env's holdouts"},
      analysis: Experiment.analysis_schema(),
      stop_on_guardrail: %Schema{type: :boolean, description: "stop when a guardrail is breached"}
    }

  @doc false
  def attrs(input), do: input |> Ket.Op.params() |> Map.drop([:env_id, :id])
end

defmodule Ket.Ops.Experiments.Create do
  @moduledoc "Op `experiments.create` (05 §8.1, §16)."

  alias Ket.Ops.Experiments.{Experiment, Fields}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Experiments.Fields

    OpenApiSpex.schema(%{
      title: "ExperimentsCreateInput",
      type: :object,
      properties:
        Map.merge(Fields.editable(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          key: %Schema{
            type: :string,
            minLength: 1,
            maxLength: 64,
            description: "a-z, 0-9, _ and -"
          },
          flag: %Schema{type: :string, description: "key of the flag whose rule assigns"}
        }),
      required: [:env_id, :key, :name, :flag, :rule_id, :primary_metric],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "experiments.create",
    summary: "Create an experiment",
    description: """
    Creates a draft experiment bound to one rule of a flag: that rule's split assigns the variants (05 §8.1), so
    server SDKs assign locally. Give the primary metric (the decision), optional secondary (exploratory) and
    guardrail metrics (harm tests), an optional layer range (mutual exclusion) and the analysis settings (default
    frequentist + sequential + CUPED, OD-48; Bayesian selectable). experiments.power sizes it before
    experiments.start.
    """,
    permission: "experiments:write",
    scope: :environment,
    input: Input,
    output: Experiment,
    http: {:post, "/api/v1/environments/:env_id/experiments"},
    risk: :write,
    toolset: :experiments,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          key: "checkout-v2",
          name: "Checkout v2",
          hypothesis: "A one-page checkout raises purchases",
          flag: "new-checkout",
          rule_id: "r0",
          primary_metric: "purchase"
        },
        output: Experiment.example(),
        note: "a 50/50 experiment on rule r0"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, e} <- Ket.Experiments.create(opts[:target].env_id, Fields.attrs(input)),
         do: {:ok, Experiment.render(e), %{key: [nil, e.key], rule_id: [nil, e.rule_id]}}
  end
end

defmodule Ket.Ops.Experiments.Update do
  @moduledoc "Op `experiments.update` (05 §8.1, §16)."

  alias Ket.Ops.Experiments.{Experiment, Fields}
  alias Ket.Ops.Icon

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Experiments.{Experiment, Fields}

    OpenApiSpex.schema(%{
      title: "ExperimentsUpdateInput",
      type: :object,
      properties:
        Fields.editable()
        |> Map.merge(Experiment.ref_properties())
        |> Map.put(:icon, Icon.input()),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "experiments.update",
    summary: "Update an experiment",
    description: """
    Changes an experiment; fields not passed are kept. Draft and stopped experiments take every field but key and
    flag; running ones only name, hypothesis, metrics, analysis and stop_on_guardrail (the rule and layer are
    frozen while running). Concluded and archived experiments are read-only, except the icon (any status; null
    removes it).
    """,
    permission: "experiments:write",
    scope: :environment,
    input: Input,
    output: Experiment,
    http: {:patch, "/api/v1/environments/:env_id/experiments/:id"},
    risk: :write,
    toolset: :experiments,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "checkout-v2",
          guardrail_metrics: ["latency"],
          analysis: %{engine: "bayesian"}
        },
        output: Experiment.example(),
        note: "add a guardrail, switch to Bayesian"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    env = opts[:target].env_id
    attrs = input |> Fields.attrs() |> Map.delete(:icon)

    with {:ok, icon} <- Icon.attrs(input, opts),
         {:ok, old} <- Ket.Experiments.get(env, input.id),
         {:ok, e} <- update(env, input.id, attrs, icon) do
      attrs = Map.merge(attrs, icon)

      changes =
        for k <- Map.keys(attrs),
            k in Map.keys(e),
            into: %{},
            do: {k, [Map.get(old, k), Map.get(e, k)]}

      {:ok, Experiment.render(e), changes}
    end
  end

  # the icon is display only, so it is set in any status and alone skips the field update
  defp update(env, id, attrs, icon) when attrs == %{} and icon != %{},
    do: Ket.Experiments.set_icon(env, id, icon.icon)

  defp update(env, id, attrs, icon) do
    with {:ok, e} <- Ket.Experiments.update(env, id, attrs) do
      if icon == %{}, do: {:ok, e}, else: Ket.Experiments.set_icon(env, e.id, icon.icon)
    end
  end
end

defmodule Ket.Ops.Experiments.Get do
  @moduledoc "Op `experiments.get` (05 §8, §16)."

  alias Ket.Ops.Experiments.Experiment

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Experiments.Experiment

    OpenApiSpex.schema(%{
      title: "ExperimentsGetInput",
      type: :object,
      properties: Experiment.ref_properties(),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "experiments.get",
    summary: "Get an experiment",
    description: """
    Returns an experiment (by `exp_` id or key): its flag rule, metrics, layer, analysis settings, status, the
    frozen rule and gate while running, and the decision once concluded. experiments.results has its analyses.
    """,
    permission: "experiments:read",
    scope: :environment,
    input: Input,
    output: Experiment,
    http: {:get, "/api/v1/environments/:env_id/experiments/:id"},
    risk: :read,
    toolset: :experiments,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "checkout-v2"},
        output: Experiment.example("running"),
        note: "by key"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, e} <- Ket.Experiments.get(opts[:target].env_id, input.id),
         do: {:ok, Experiment.render(e)}
  end
end

defmodule Ket.Ops.Experiments.List do
  @moduledoc "Op `experiments.list` (05 §8, §16)."

  alias Ket.Ops.Experiments.Experiment
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "ExperimentsListInput",
      type: :object,
      properties:
        Map.merge(Page.search_input("key, name or hypothesis"), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          status: %Schema{type: :string, enum: ~w(draft running stopped concluded archived)},
          archived: %Schema{
            type: :boolean,
            description: "false leaves archived experiments out (default: every status)"
          }
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Experiments.Experiment
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "ExperimentsListOutput",
      type: :object,
      properties: %{
        experiments: %Schema{type: :array, items: Experiment},
        next: Page.next(),
        total: Page.total()
      }
    })
  end

  use Ket.Op,
    name: "experiments.list",
    summary: "List experiments",
    description: """
    Lists the environment's experiments (or only one `status`; `archived: false` leaves archived ones out), newest
    first, `limit` per page (default 50); pass `next` as `after` for the following page. `q` searches key, name and
    hypothesis; `total` counts the matches.
    """,
    permission: "experiments:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/experiments"},
    risk: :read,
    toolset: :experiments,
    core: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", status: "running"},
        output: %{experiments: [Experiment.example("running")], next: nil, total: 1},
        note: "running experiments"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    status = input.status && String.to_existing_atom(input.status)
    page = Page.opts(input) ++ [status: status, archived: input.archived]

    with {:ok, {es, next, total}} <- Ket.Experiments.page(opts[:target].env_id, page),
         do: {:ok, %{experiments: Enum.map(es, &Experiment.render/1), next: next, total: total}}
  end
end

defmodule Ket.Ops.Experiments.Archive do
  @moduledoc "Op `experiments.archive` (05 §8.5, §16)."

  alias Ket.Ops.Experiments.Experiment

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Experiments.Experiment

    OpenApiSpex.schema(%{
      title: "ExperimentsArchiveInput",
      type: :object,
      properties: Experiment.ref_properties(),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "experiments.archive",
    summary: "Archive an experiment",
    description: """
    Archives a draft, stopped or concluded experiment: it leaves the default lists, its layer range is freed and
    its results stay readable. A running experiment must be stopped or concluded first.
    """,
    permission: "experiments:write",
    scope: :environment,
    input: Input,
    output: Experiment,
    http: {:post, "/api/v1/environments/:env_id/experiments/:id/archive"},
    risk: :write,
    toolset: :experiments,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "checkout-v2"},
        output: Experiment.example("archived"),
        note: "archive"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, e} <- Ket.Experiments.archive(opts[:target].env_id, input.id),
         do: {:ok, Experiment.render(e), %{status: [nil, e.status]}}
  end
end
