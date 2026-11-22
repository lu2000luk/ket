# Eval Ops (04 §15.3, §25.8, #168): datasets and evaluators per project, runs, results and online evals per env.

defmodule Ket.Ops.AI.EvalDatasets.List do
  @moduledoc "Op `ai_eval_datasets.list` (04 §15.3)."
  alias Ket.AI.Evals
  alias Ket.Ops.AI.Eval
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiEvalDatasetsListInput",
      type: :object,
      properties: Map.merge(Eval.project(), Page.input()),
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiEvalDatasetsListOutput",
      type: :object,
      properties: %{datasets: %Schema{type: :array, items: Eval.Dataset}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "ai_eval_datasets.list",
    summary: "List AI eval datasets",
    description:
      "Lists the eval datasets of a project (04 §15.3) by slug with their item counts. Paged by limit (default 50) and after.",
    permission: "ai:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/ai/eval-datasets"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{project_id: Eval.id("prj")},
        output: %{datasets: [Eval.dataset_example()], next: nil},
        note: "every dataset"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {rows, next}} <-
           Evals.list_datasets(opts[:target].project_id, Page.opts(input)),
         do: {:ok, %{datasets: Enum.map(rows, &Eval.dataset/1), next: next}}
  end
end

defmodule Ket.Ops.AI.EvalDatasets.Get do
  @moduledoc "Op `ai_eval_datasets.get` (04 §15.3)."
  alias Ket.AI.Evals
  alias Ket.Ops.AI.Eval

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiEvalDatasetsGetInput",
      type: :object,
      properties: Map.merge(Eval.project(), Eval.dataset_ref()),
      required: [:project_id, :dataset],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_eval_datasets.get",
    summary: "Get an AI eval dataset",
    description: "One eval dataset of the project by id or slug, with its item count (04 §15.3).",
    permission: "ai:read",
    scope: :project,
    input: Input,
    output: Eval.Dataset,
    http: {:get, "/api/v1/projects/:project_id/ai/eval-datasets/:dataset"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{project_id: Eval.id("prj"), dataset: "support-tickets"},
        output: Eval.dataset_example(),
        note: "by slug"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, d} <- Evals.fetch_dataset(opts[:target].project_id, input.dataset),
         do: {:ok, Eval.dataset(d)}
  end
end

defmodule Ket.Ops.AI.EvalDatasets.Create do
  @moduledoc "Op `ai_eval_datasets.create` (04 §15.3)."
  alias Ket.AI.Evals
  alias Ket.Ops.AI.Eval
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiEvalDatasetsCreateInput",
      type: :object,
      properties:
        Map.merge(Eval.project(), %{
          slug: Eval.slug(),
          name: %Schema{
            type: :string,
            minLength: 1,
            maxLength: 200,
            description: "default: the slug"
          },
          description: %Schema{type: :string, maxLength: 2000},
          items: Eval.items()
        }),
      required: [:project_id, :slug],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_eval_datasets.create",
    summary: "Create an AI eval dataset",
    description: """
    Creates an eval dataset in a project (04 §15.3), optionally with its first items (up to 1000; more with
    ai_eval_datasets.add_items or ai_eval_datasets.import). An item is {input: text} (one user message) or
    {messages: [{role, content}]} for model subjects, and/or {variables: {}} for prompt subjects, with an optional
    expected output text and metadata.
    """,
    permission: "ai:write",
    scope: :project,
    input: Input,
    output: Eval.Dataset,
    http: {:post, "/api/v1/projects/:project_id/ai/eval-datasets"},
    risk: :write,
    toolset: :ai,
    undo: {:inverse, "ai_eval_datasets.delete"},
    examples: [
      %{
        input: %{
          project_id: Eval.id("prj"),
          slug: "support-tickets",
          name: "Support tickets",
          items: [
            %{"input" => "How do I reset my password?", "expected" => "Settings > Security"}
          ]
        },
        output: Eval.dataset_example(%{item_count: 1}),
        note: "a dataset with one item"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    pid = opts[:target].project_id

    with {:ok, d} <-
           Evals.create_dataset(
             pid,
             Map.take(input, [:slug, :name, :description]) |> drop_nil()
           ) do
      changes = %{
        slug: [nil, d.slug],
        name: [nil, d.name],
        items: [nil, length(input.items || [])]
      }

      add_initial(pid, d, input.items, changes)
    end
  end

  defp add_initial(pid, d, [_ | _] = items, changes) do
    with {:ok, {d, _ids}} <- Evals.add_items(pid, d.id, Eval.strings(items)),
         do: {:ok, Eval.dataset(d), changes}
  end

  defp add_initial(_pid, d, _items, changes), do: {:ok, Eval.dataset(d), changes}

  defp drop_nil(m), do: Map.reject(m, fn {_, v} -> is_nil(v) end)
end

defmodule Ket.Ops.AI.EvalDatasets.Update do
  @moduledoc "Op `ai_eval_datasets.update` (04 §15.3)."
  alias Ket.AI.Evals
  alias Ket.Ops.AI.Eval
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiEvalDatasetsUpdateInput",
      type: :object,
      properties:
        Map.merge(Eval.project(), Eval.dataset_ref())
        |> Map.merge(%{
          name: %Schema{type: :string, minLength: 1, maxLength: 200},
          description: %Schema{type: :string, maxLength: 2000}
        }),
      required: [:project_id, :dataset],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_eval_datasets.update",
    summary: "Update an AI eval dataset",
    description:
      "Renames an eval dataset or changes its description; omitted fields keep their value.",
    permission: "ai:write",
    scope: :project,
    input: Input,
    output: Eval.Dataset,
    http: {:patch, "/api/v1/projects/:project_id/ai/eval-datasets/:dataset"},
    risk: :write,
    toolset: :ai,
    examples: [
      %{
        input: %{project_id: Eval.id("prj"), dataset: "support-tickets", name: "Tickets (EN)"},
        output: Eval.dataset_example(%{name: "Tickets (EN)"}),
        note: "rename"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs = input |> Map.take([:name, :description]) |> Map.reject(fn {_, v} -> is_nil(v) end)

    with {:ok, {d, old}} <-
           Evals.update_dataset(opts[:target].project_id, input.dataset, attrs),
         do: {:ok, Eval.dataset(d), Eval.changes(Eval.dataset(d), Eval.dataset(old))}
  end
end

defmodule Ket.Ops.AI.EvalDatasets.Delete do
  @moduledoc "Op `ai_eval_datasets.delete` (04 §15.3)."
  alias Ket.AI.Evals
  alias Ket.Ops.AI.Eval

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiEvalDatasetsDeleteInput",
      type: :object,
      properties: Map.merge(Eval.project(), Eval.dataset_ref()),
      required: [:project_id, :dataset],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_eval_datasets.delete",
    summary: "Delete an AI eval dataset",
    description:
      "Deletes an eval dataset (soft: its slug can be reused; past runs keep their results and summary).",
    permission: "ai:write",
    scope: :project,
    input: Input,
    output: Eval.Dataset,
    http: {:delete, "/api/v1/projects/:project_id/ai/eval-datasets/:dataset"},
    risk: :destructive,
    toolset: :ai,
    confirm: :destructive,
    undo: :soft_delete,
    examples: [
      %{
        input: %{project_id: Eval.id("prj"), dataset: "support-tickets"},
        output: Eval.dataset_example(),
        note: "delete"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, d} <- Evals.delete_dataset(opts[:target].project_id, input.dataset),
         do: {:ok, Eval.dataset(d), %{id: [d.id, nil]}}
  end
end

defmodule Ket.Ops.AI.EvalDatasets.AddItems do
  @moduledoc "Op `ai_eval_datasets.add_items` (04 §15.3)."
  alias Ket.AI.Evals
  alias Ket.Ops.AI.Eval
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiEvalDatasetsAddItemsInput",
      type: :object,
      properties: Map.merge(Eval.project(), Eval.dataset_ref()) |> Map.put(:items, Eval.items()),
      required: [:project_id, :dataset, :items],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiEvalDatasetsAddItemsOutput",
      type: :object,
      properties: %{
        dataset: Eval.Dataset,
        item_ids: %Schema{type: :array, items: %Schema{type: :string}}
      }
    })
  end

  use Ket.Op,
    name: "ai_eval_datasets.add_items",
    summary: "Add items to an AI eval dataset",
    description: """
    Adds up to 1000 items to an eval dataset (at most 100 000 per dataset, 64 KB each). An item is {input: text}
    or {messages: [{role, content}]} (model subjects) and/or {variables: {}} (prompt subjects), with optional
    expected (text; JSON is stored as its text) and metadata. Use it for "add to dataset" from the playground.
    """,
    permission: "ai:write",
    scope: :project,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/projects/:project_id/ai/eval-datasets/:dataset/items"},
    risk: :write,
    toolset: :ai,
    examples: [
      %{
        input: %{
          project_id: Eval.id("prj"),
          dataset: "support-tickets",
          items: [
            %{"variables" => %{"ticket" => "Login fails"}, "expected" => "Reset your password"}
          ]
        },
        output: %{dataset: Eval.dataset_example(%{item_count: 121}), item_ids: [Eval.id("dsi")]},
        note: "one prompt-variables item"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {d, ids}} <-
           Evals.add_items(
             opts[:target].project_id,
             input.dataset,
             Eval.strings(input.items)
           ),
         do: {:ok, %{dataset: Eval.dataset(d), item_ids: ids}, %{items: [nil, length(ids)]}}
  end
end

defmodule Ket.Ops.AI.EvalDatasets.Import do
  @moduledoc "Op `ai_eval_datasets.import` (04 §15.3)."
  alias Ket.AI.Evals
  alias Ket.Ops.AI.Eval
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiEvalDatasetsImportInput",
      type: :object,
      properties:
        Map.merge(Eval.project(), Eval.dataset_ref())
        |> Map.merge(%{
          format: %Schema{type: :string, enum: ["csv", "jsonl"]},
          data: %Schema{type: :string, maxLength: 8_388_608, description: "the file's text"}
        }),
      required: [:project_id, :dataset, :format, :data],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_eval_datasets.import",
    summary: "Import AI eval dataset items",
    description: """
    Imports up to 1000 items into an eval dataset from CSV or JSONL text (8 MB max). CSV: a header row; columns
    input (one user message), messages (JSON), variables (JSON), expected, metadata (JSON); any other column is a
    prompt variable of that name. JSONL: one item object per line, as ai_eval_datasets.add_items takes.
    """,
    permission: "ai:write",
    scope: :project,
    input: Input,
    output: Ket.Ops.AI.EvalDatasets.AddItems.Output,
    http: {:post, "/api/v1/projects/:project_id/ai/eval-datasets/:dataset/import"},
    risk: :write,
    toolset: :ai,
    examples: [
      %{
        input: %{
          project_id: Eval.id("prj"),
          dataset: "support-tickets",
          format: "csv",
          data: "ticket,expected\nLogin fails,Reset your password\n"
        },
        output: %{dataset: Eval.dataset_example(%{item_count: 121}), item_ids: [Eval.id("dsi")]},
        note: "CSV whose ticket column is a prompt variable"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {d, ids}} <-
           Evals.import_items(
             opts[:target].project_id,
             input.dataset,
             input.format,
             input.data
           ),
         do:
           {:ok, %{dataset: Eval.dataset(d), item_ids: ids},
            %{format: [nil, input.format], items: [nil, length(ids)]}}
  end
end

defmodule Ket.Ops.AI.EvalDatasets.ListItems do
  @moduledoc "Op `ai_eval_datasets.list_items` (04 §15.3)."
  alias Ket.AI.Evals
  alias Ket.Ops.AI.Eval
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiEvalDatasetsListItemsInput",
      type: :object,
      properties: Map.merge(Eval.project(), Eval.dataset_ref()) |> Map.merge(Page.input()),
      required: [:project_id, :dataset],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiEvalDatasetsListItemsOutput",
      type: :object,
      properties: %{items: %Schema{type: :array, items: Eval.Item}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "ai_eval_datasets.list_items",
    summary: "List AI eval dataset items",
    description:
      "Lists a dataset's items in insertion order. Paged by limit (default 50) and after.",
    permission: "ai:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/ai/eval-datasets/:dataset/items"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{project_id: Eval.id("prj"), dataset: "support-tickets", limit: 1},
        output: %{items: [Eval.item_example()], next: nil},
        note: "first item"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {_d, {rows, next}}} <-
           Evals.list_items(opts[:target].project_id, input.dataset, Page.opts(input)),
         do: {:ok, %{items: Enum.map(rows, &Eval.item/1), next: next}}
  end
end

defmodule Ket.Ops.AI.EvalDatasets.DeleteItems do
  @moduledoc "Op `ai_eval_datasets.delete_items` (04 §15.3)."
  alias Ket.AI.Evals
  alias Ket.Ops.AI.Eval
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiEvalDatasetsDeleteItemsInput",
      type: :object,
      properties:
        Map.merge(Eval.project(), Eval.dataset_ref())
        |> Map.put(:item_ids, %Schema{
          type: :array,
          minItems: 1,
          maxItems: 1000,
          items: %Schema{type: :string},
          description: "item ids (`dsi_...`)"
        }),
      required: [:project_id, :dataset, :item_ids],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiEvalDatasetsDeleteItemsOutput",
      type: :object,
      properties: %{dataset: Eval.Dataset, deleted: %Schema{type: :integer}}
    })
  end

  use Ket.Op,
    name: "ai_eval_datasets.delete_items",
    summary: "Delete AI eval dataset items",
    description:
      "Deletes items of a dataset by id; ids of other datasets are ignored. Past run results stay.",
    permission: "ai:write",
    scope: :project,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/projects/:project_id/ai/eval-datasets/:dataset/items/delete"},
    risk: :destructive,
    toolset: :ai,
    confirm: :destructive,
    undo: :irreversible,
    examples: [
      %{
        input: %{
          project_id: Eval.id("prj"),
          dataset: "support-tickets",
          item_ids: [Eval.id("dsi")]
        },
        output: %{dataset: Eval.dataset_example(%{item_count: 119}), deleted: 1},
        note: "delete one item"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {d, n}} <-
           Evals.delete_items(opts[:target].project_id, input.dataset, input.item_ids),
         do: {:ok, %{dataset: Eval.dataset(d), deleted: n}, %{item_ids: [input.item_ids, nil]}}
  end
end

# --- evaluators ---------------------------------------------------------------------------------------------------

defmodule Ket.Ops.AI.Evaluators.List do
  @moduledoc "Op `ai_evaluators.list` (04 §15.3)."
  alias Ket.AI.Evals
  alias Ket.Ops.AI.Eval
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiEvaluatorsListInput",
      type: :object,
      properties: Map.merge(Eval.project(), Page.input()),
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiEvaluatorsListOutput",
      type: :object,
      properties: %{evaluators: %Schema{type: :array, items: Eval.Evaluator}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "ai_evaluators.list",
    summary: "List AI evaluators",
    description:
      "Lists the eval evaluators of a project by slug (04 §15.3). Paged by limit and after.",
    permission: "ai:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/ai/evaluators"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{project_id: Eval.id("prj")},
        output: %{evaluators: [Eval.evaluator_example()], next: nil},
        note: "every evaluator"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {rows, next}} <-
           Evals.list_evaluators(opts[:target].project_id, Page.opts(input)),
         do: {:ok, %{evaluators: Enum.map(rows, &Eval.evaluator/1), next: next}}
  end
end

defmodule Ket.Ops.AI.Evaluators.Get do
  @moduledoc "Op `ai_evaluators.get` (04 §15.3)."
  alias Ket.AI.Evals
  alias Ket.Ops.AI.Eval

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiEvaluatorsGetInput",
      type: :object,
      properties: Map.merge(Eval.project(), Eval.evaluator_ref()),
      required: [:project_id, :evaluator],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_evaluators.get",
    summary: "Get an AI evaluator",
    description:
      "One evaluator of the project by id or slug, with its kind and config (04 §15.3).",
    permission: "ai:read",
    scope: :project,
    input: Input,
    output: Eval.Evaluator,
    http: {:get, "/api/v1/projects/:project_id/ai/evaluators/:evaluator"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{project_id: Eval.id("prj"), evaluator: "helpful"},
        output: Eval.evaluator_example(),
        note: "by slug"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, e} <- Evals.fetch_evaluator(opts[:target].project_id, input.evaluator),
         do: {:ok, Eval.evaluator(e)}
  end
end

defmodule Ket.Ops.AI.Evaluators.Create do
  @moduledoc "Op `ai_evaluators.create` (04 §15.3)."
  alias Ket.AI.Evals
  alias Ket.Ops.AI.Eval

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiEvaluatorsCreateInput",
      type: :object,
      properties:
        Eval.project() |> Map.merge(Eval.evaluator_fields()) |> Map.put(:slug, Eval.slug()),
      required: [:project_id, :slug, :kind],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_evaluators.create",
    summary: "Create an AI evaluator",
    description: """
    Creates an evaluator (04 §15.3). kind: exact (output equals expected), regex (pattern matches), contains
    (values or expected found; share as score), json_schema (output is JSON matching schema), llm_judge (a judge
    model, default alias ket.judge, classifies the output with the rubric; labels map verdicts to scores; the call
    costs money and counts toward spend and run caps) or script (hook ai.eval.score of the env's scripts returns
    a number, boolean or {score, passed, reason}). Scores are 0..1.
    """,
    permission: "ai:write",
    scope: :project,
    input: Input,
    output: Eval.Evaluator,
    http: {:post, "/api/v1/projects/:project_id/ai/evaluators"},
    risk: :write,
    toolset: :ai,
    undo: {:inverse, "ai_evaluators.delete"},
    examples: [
      %{
        input: %{
          project_id: Eval.id("prj"),
          slug: "helpful",
          name: "Helpful and correct",
          kind: "llm_judge",
          config: %{"rubric" => "Pass when the answer is correct and solves the ticket."}
        },
        output: Eval.evaluator_example(),
        note: "an LLM judge"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs =
      %{
        slug: input.slug,
        name: input.name,
        kind: input.kind,
        config: Eval.strings(input.config || %{})
      }
      |> Map.reject(fn {_, v} -> is_nil(v) end)

    with {:ok, e} <- Evals.create_evaluator(opts[:target].project_id, attrs),
         do: {:ok, Eval.evaluator(e)}
  end
end

defmodule Ket.Ops.AI.Evaluators.Update do
  @moduledoc "Op `ai_evaluators.update` (04 §15.3)."
  alias Ket.AI.Evals
  alias Ket.Ops.AI.Eval

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiEvaluatorsUpdateInput",
      type: :object,
      properties:
        Eval.project() |> Map.merge(Eval.evaluator_ref()) |> Map.merge(Eval.evaluator_fields()),
      required: [:project_id, :evaluator],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_evaluators.update",
    summary: "Update an AI evaluator",
    description:
      "Changes an evaluator's name, kind or config (checked again); omitted fields keep their value. Runs already finished keep their scores.",
    permission: "ai:write",
    scope: :project,
    input: Input,
    output: Eval.Evaluator,
    http: {:patch, "/api/v1/projects/:project_id/ai/evaluators/:evaluator"},
    risk: :write,
    toolset: :ai,
    examples: [
      %{
        input: %{project_id: Eval.id("prj"), evaluator: "helpful", name: "Helpful"},
        output: Eval.evaluator_example(%{name: "Helpful"}),
        note: "rename"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs =
      %{name: input.name, kind: input.kind, config: input.config && Eval.strings(input.config)}
      |> Map.reject(fn {_, v} -> is_nil(v) end)

    with {:ok, {e, old}} <-
           Evals.update_evaluator(opts[:target].project_id, input.evaluator, attrs),
         do: {:ok, Eval.evaluator(e), Eval.changes(Eval.evaluator(e), Eval.evaluator(old))}
  end
end

defmodule Ket.Ops.AI.Evaluators.Delete do
  @moduledoc "Op `ai_evaluators.delete` (04 §15.3)."
  alias Ket.AI.Evals
  alias Ket.Ops.AI.Eval

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiEvaluatorsDeleteInput",
      type: :object,
      properties: Map.merge(Eval.project(), Eval.evaluator_ref()),
      required: [:project_id, :evaluator],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_evaluators.delete",
    summary: "Delete an AI evaluator",
    description:
      "Deletes an evaluator (soft). Online evals that list it skip it; finished runs keep their scores.",
    permission: "ai:write",
    scope: :project,
    input: Input,
    output: Eval.Evaluator,
    http: {:delete, "/api/v1/projects/:project_id/ai/evaluators/:evaluator"},
    risk: :destructive,
    toolset: :ai,
    confirm: :destructive,
    undo: :soft_delete,
    examples: [
      %{
        input: %{project_id: Eval.id("prj"), evaluator: "helpful"},
        output: Eval.evaluator_example(),
        note: "delete"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, e} <- Evals.delete_evaluator(opts[:target].project_id, input.evaluator),
         do: {:ok, Eval.evaluator(e), %{id: [e.id, nil]}}
  end
end

# --- runs ---------------------------------------------------------------------------------------------------------

defmodule Ket.Ops.AI.EvalRuns.Create do
  @moduledoc "Op `ai_eval_runs.create` (04 §15.3)."
  alias Ket.AI.Evals
  alias Ket.Ops.AI.Eval
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiEvalRunsCreateInput",
      type: :object,
      properties:
        Map.merge(Eval.env(), %{
          dataset: %Schema{type: :string, description: "Dataset id (`dst_...`) or slug"},
          subjects: %Schema{
            type: :array,
            minItems: 1,
            maxItems: 4,
            items: %Schema{type: :object, additionalProperties: true},
            description:
              "[{model: alias | <provider>/<model>}] or [{prompt: slug, label?: (default production) | version?: n, model?: override}]"
          },
          evaluators: Eval.evaluators(),
          params: %Schema{
            type: :object,
            additionalProperties: true,
            description: "request fields in OpenAI Chat names (temperature, max_tokens, ...)"
          },
          cost_cap_micros: %Schema{
            type: :integer,
            minimum: 1,
            description:
              "the run stops before it would spend more (micro-USD, subject and judge calls)"
          },
          max_items: %Schema{type: :integer, minimum: 1, maximum: 10_000},
          name: %Schema{type: :string, maxLength: 200}
        }),
      required: [:env_id, :dataset, :subjects, :evaluators, :cost_cap_micros],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_eval_runs.create",
    summary: "Start an AI eval run",
    description: """
    Runs 1 to 4 subjects over a dataset's items in the background and scores every output with the evaluators
    (04 §15.3), e.g. "prompt v3 vs v2 on dataset X": subjects [{prompt: "x", version: 3}, {prompt: "x",
    version: 2}]. A subject is an alias or <provider>/<model> (items need messages) or a managed prompt by label or
    version (rendered with the item's variables). Calls are real provider requests counted in spend; the run stops
    as capped before passing cost_cap_micros. Poll ai_eval_runs.get; rows via ai_eval_results.list.
    """,
    permission: "ai:write",
    scope: :environment,
    input: Input,
    output: Eval.Run,
    http: {:post, "/api/v1/environments/:env_id/ai/eval-runs"},
    risk: :write,
    toolset: :ai,
    long_running: true,
    examples: [
      %{
        input: %{
          env_id: Eval.id("env"),
          dataset: "support-tickets",
          subjects: [
            %{"prompt" => "support-reply", "version" => 3},
            %{"prompt" => "support-reply", "version" => 2}
          ],
          evaluators: ["helpful"],
          params: %{"max_tokens" => 400},
          cost_cap_micros: 2_000_000,
          name: "v3 vs v2"
        },
        output:
          Eval.run_example(%{
            status: "queued",
            items_done: 0,
            cost_micros: 0,
            summary: %{},
            started_at: nil,
            finished_at: nil
          }),
        note: "compare two prompt versions, at most $2"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    attrs = %{
      dataset: input.dataset,
      subjects: Eval.strings(input.subjects),
      evaluators: input.evaluators,
      params: input.params && Eval.strings(input.params),
      cost_cap_micros: input.cost_cap_micros,
      max_items: input.max_items,
      name: input.name
    }

    with {:ok, r} <- Evals.create_run(opts[:target], attrs, Eval.created_by(actor)),
         do: {:ok, Eval.run(r)}
  end
end

defmodule Ket.Ops.AI.EvalRuns.List do
  @moduledoc "Op `ai_eval_runs.list` (04 §15.3)."
  alias Ket.AI.Evals
  alias Ket.Ops.AI.Eval
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiEvalRunsListInput",
      type: :object,
      properties:
        Eval.env()
        |> Map.merge(Page.input())
        |> Map.put(:status, %Schema{
          type: :string,
          enum: ~w(queued running completed capped canceled failed)
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiEvalRunsListOutput",
      type: :object,
      properties: %{runs: %Schema{type: :array, items: Eval.Run}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "ai_eval_runs.list",
    summary: "List AI eval runs",
    description:
      "Lists the eval runs of this environment, newest first, optionally by status. Paged by limit and after.",
    permission: "ai:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/ai/eval-runs"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{env_id: Eval.id("env"), status: "completed"},
        output: %{runs: [Eval.run_example()], next: nil},
        note: "finished runs"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    status = input.status && String.to_existing_atom(input.status)

    with {:ok, {rows, next}} <-
           Evals.list_runs(opts[:target].env_id, Page.opts(input) ++ [status: status]),
         do: {:ok, %{runs: Enum.map(rows, &Eval.run/1), next: next}}
  end
end

defmodule Ket.Ops.AI.EvalRuns.Get do
  @moduledoc "Op `ai_eval_runs.get` (04 §15.3)."
  alias Ket.AI.Evals
  alias Ket.Ops.AI.Eval
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiEvalRunsGetInput",
      type: :object,
      properties:
        Map.put(Eval.env(), :id, %Schema{type: :string, description: "Run id (`evr_...`)"}),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_eval_runs.get",
    summary: "Get an AI eval run",
    description: """
    One eval run: status (queued, running, completed, capped, canceled, failed), progress (items_done of
    items_total pairs), cost so far and the summary per subject index and evaluator id (count, scored, passed,
    mean score).
    """,
    permission: "ai:read",
    scope: :environment,
    input: Input,
    output: Eval.Run,
    http: {:get, "/api/v1/environments/:env_id/ai/eval-runs/:id"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{env_id: Eval.id("env"), id: Eval.id("evr")},
        output: Eval.run_example(),
        note: "one run"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, r} <- Evals.get_run(opts[:target].env_id, input.id), do: {:ok, Eval.run(r)}
  end
end

defmodule Ket.Ops.AI.EvalRuns.Cancel do
  @moduledoc "Op `ai_eval_runs.cancel` (04 §15.3)."
  alias Ket.AI.Evals
  alias Ket.Ops.AI.Eval
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiEvalRunsCancelInput",
      type: :object,
      properties:
        Map.put(Eval.env(), :id, %Schema{type: :string, description: "Run id (`evr_...`)"}),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_eval_runs.cancel",
    summary: "Cancel an AI eval run",
    description:
      "Cancels a queued or running eval run; a running one stops before its next batch of 4 items. Scores so far stay.",
    permission: "ai:write",
    scope: :environment,
    input: Input,
    output: Eval.Run,
    http: {:post, "/api/v1/environments/:env_id/ai/eval-runs/:id/cancel"},
    risk: :write,
    toolset: :ai,
    examples: [
      %{
        input: %{env_id: Eval.id("env"), id: Eval.id("evr")},
        output: Eval.run_example(%{status: "canceled", items_done: 40}),
        note: "stop a run"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {r, old}} <- Evals.cancel_run(opts[:target].env_id, input.id),
         do: {:ok, Eval.run(r), %{status: [Atom.to_string(old.status), "canceled"]}}
  end
end

defmodule Ket.Ops.AI.EvalResults.List do
  @moduledoc "Op `ai_eval_results.list` (04 §15.3)."
  alias Ket.AI.Evals
  alias Ket.AI.Evals.Results
  alias Ket.Ops.AI.Eval
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiEvalResultsListInput",
      type: :object,
      properties:
        Eval.env()
        |> Map.merge(Page.input())
        |> Map.merge(%{
          run_id: %Schema{type: :string, description: "Run id (`evr_...`)"},
          online_eval_id: %Schema{type: :string, description: "Online eval id (`evo_...`)"}
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiEvalResultsListOutput",
      type: :object,
      properties: %{results: %Schema{type: :array, items: Eval.Result}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "ai_eval_results.list",
    summary: "List AI eval results",
    description: """
    The per-item score rows (ClickHouse ai_eval_results) of one eval run (run_id) or one online eval
    (online_eval_id): item or request, subject, evaluator, score, passed, reason or error, the scored output, the
    subject call's and the evaluator's cost and the latency. Oldest first, paged by limit and after. An online
    eval's output is a live end-user response: "[pii]" without pii:read.
    """,
    permission: "ai:read",
    pii_output: true,
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/ai/eval-results"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{env_id: Eval.id("env"), run_id: Eval.id("evr"), limit: 1},
        output: %{results: [Eval.result_example()], next: nil},
        note: "a run's first row"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    env_id = opts[:target].env_id

    filter =
      case {input.run_id, input.online_eval_id} do
        {nil, nil} ->
          {:error, Ket.Error.new(:invalid_input, "give run_id or online_eval_id")}

        {r, nil} ->
          with {:ok, _} <- Evals.get_run(env_id, r), do: {:ok, %{run_id: r}}

        {nil, o} ->
          with {:ok, _} <- Evals.get_online(env_id, o), do: {:ok, %{online_eval_id: o}}

        _ ->
          {:error, Ket.Error.new(:invalid_input, "give run_id or online_eval_id, not both")}
      end

    with {:ok, f} <- filter,
         {:ok, {rows, next}} <- Results.list(env_id, f, Page.opts(input)),
         do: {:ok, %{results: mask(rows, f, opts[:mask_pii]), next: next}}
  end

  # online rows hold live production responses (04 §15.2: bodies need pii:read); a run's rows are dataset outputs
  defp mask(rows, %{online_eval_id: _}, %MapSet{}), do: Enum.map(rows, &%{&1 | output: "[pii]"})
  defp mask(rows, _filter, _mask), do: rows
end

defmodule Ket.Ops.AI.Evals.Score do
  @moduledoc "Op `ai_evals.score` (04 §15.3)."
  alias Ket.AI.Evals
  alias Ket.AI.Evals.Scorer
  alias Ket.AI.Snapshot
  alias Ket.Ops.AI.Eval
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiEvalsScoreInput",
      type: :object,
      properties:
        Map.merge(Eval.env(), %{
          evaluators: Eval.evaluators(),
          output: %Schema{
            type: :string,
            maxLength: 262_144,
            description: "the model output to score"
          },
          expected: %Schema{type: :string, maxLength: 262_144},
          input: %Schema{
            type: :string,
            maxLength: 262_144,
            description: "the prompt text, for judges"
          },
          metadata: %Schema{type: :object, additionalProperties: true}
        }),
      required: [:env_id, :evaluators, :output],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiEvalsScoreOutput",
      type: :object,
      properties: %{scores: %Schema{type: :array, items: Eval.Score}}
    })
  end

  use Ket.Op,
    name: "ai_evals.score",
    summary: "Score an AI output",
    description: """
    Scores one output with evaluators now, without a dataset or run (04 §15.3): useful to try an evaluator or
    to score an answer an agent produced. llm_judge evaluators make a real (counted) judge call; script ones run
    hook ai.eval.score in this environment. Nothing is stored.
    """,
    permission: "ai:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/ai/evals/score"},
    risk: :write,
    toolset: :ai,
    examples: [
      %{
        input: %{
          env_id: Eval.id("env"),
          evaluators: ["helpful"],
          input: "How do I reset my password?",
          output: "Open Settings, then Security, then Reset password."
        },
        output: %{scores: [Eval.score_example()]},
        note: "judge one answer"
      }
    ]

  # the judge and script calls run here, outside the Op's write transaction
  @impl true
  def prepare(_actor, input, opts) do
    t = opts[:target]

    with {:ok, es} <- Evals.evaluators(t.project_id, input.evaluators) do
      snap = Snapshot.get(t.env_id)

      subject = %{
        output: input.output,
        expected: input.expected,
        input: %{},
        input_text: input.input || "",
        metadata: Eval.strings(input.metadata || %{})
      }

      ctx = %{env_id: t.env_id, snap: snap, request_id: opts[:request_id], subject: nil}
      scores = for e <- es, do: Eval.score(e, Scorer.score(e, subject, ctx))
      {:ok, Keyword.put(opts, :scores, scores)}
    end
  end

  @impl true
  def run(actor, input, opts) do
    case opts[:scores] do
      nil -> with {:ok, opts} <- prepare(actor, input, opts), do: run(actor, input, opts)
      scores -> {:ok, %{scores: scores}, %{evaluators: [nil, input.evaluators]}}
    end
  end
end

# --- online evals -------------------------------------------------------------------------------------------------

defmodule Ket.Ops.AI.OnlineEvals.List do
  @moduledoc "Op `ai_online_evals.list` (04 §15.3)."
  alias Ket.AI.Evals
  alias Ket.Ops.AI.Eval
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiOnlineEvalsListInput",
      type: :object,
      properties: Map.merge(Eval.env(), Page.input()),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiOnlineEvalsListOutput",
      type: :object,
      properties: %{online_evals: %Schema{type: :array, items: Eval.Online}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "ai_online_evals.list",
    summary: "List AI online evals",
    description:
      "Lists this environment's online evals (sampled live-request scoring, 04 §15.3). Paged by limit and after.",
    permission: "ai:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/ai/online-evals"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{env_id: Eval.id("env")},
        output: %{online_evals: [Eval.online_example()], next: nil},
        note: "every online eval"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {rows, next}} <- Evals.list_online(opts[:target].env_id, Page.opts(input)),
         do: {:ok, %{online_evals: Enum.map(rows, &Eval.online/1), next: next}}
  end
end

defmodule Ket.Ops.AI.OnlineEvals.Get do
  @moduledoc "Op `ai_online_evals.get` (04 §15.3)."
  alias Ket.AI.Evals
  alias Ket.Ops.AI.Eval
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiOnlineEvalsGetInput",
      type: :object,
      properties:
        Map.put(Eval.env(), :id, %Schema{type: :string, description: "Online eval id (`evo_...`)"}),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_online_evals.get",
    summary: "Get an AI online eval",
    description:
      "One online eval of this environment: its evaluators, sample rate and model filter.",
    permission: "ai:read",
    scope: :environment,
    input: Input,
    output: Eval.Online,
    http: {:get, "/api/v1/environments/:env_id/ai/online-evals/:id"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{env_id: Eval.id("env"), id: Eval.id("evo")},
        output: Eval.online_example(),
        note: "one"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, o} <- Evals.get_online(opts[:target].env_id, input.id),
         do: {:ok, Eval.online(o)}
  end
end

defmodule Ket.Ops.AI.OnlineEvals.Create do
  @moduledoc "Op `ai_online_evals.create` (04 §15.3)."
  alias Ket.AI.Evals
  alias Ket.Ops.AI.Eval

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiOnlineEvalsCreateInput",
      type: :object,
      properties: Map.merge(Eval.env(), Eval.online_fields()),
      required: [:env_id, :name, :evaluators, :sample_rate],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_online_evals.create",
    summary: "Create an AI online eval",
    description: """
    Scores a sampled share of this environment's served chat requests (sample_rate, 0 < rate ≤ 1; models limits it
    to requested models or aliases) with evaluators, asynchronously after each sampled response (04 §15.3).
    Requests a hook set to log mode none or metadata are never sampled. llm_judge evaluators make counted judge
    calls per sample. Rows via ai_eval_results.list with online_eval_id. Takes effect within seconds.
    """,
    permission: "ai:write",
    scope: :environment,
    input: Input,
    output: Eval.Online,
    http: {:post, "/api/v1/environments/:env_id/ai/online-evals"},
    risk: :write,
    toolset: :ai,
    confirm: :production,
    undo: {:inverse, "ai_online_evals.delete"},
    examples: [
      %{
        input: %{
          env_id: Eval.id("env"),
          name: "1% of support answers",
          evaluators: ["helpful"],
          sample_rate: 0.01,
          models: ["support"]
        },
        output: Eval.online_example(),
        note: "judge 1% of one alias's answers"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs =
      input
      |> Map.take([:name, :evaluators, :sample_rate, :models, :enabled])
      |> Map.reject(fn {_, v} -> is_nil(v) end)

    with {:ok, o} <- Evals.create_online(opts[:target], attrs), do: {:ok, Eval.online(o)}
  end
end

defmodule Ket.Ops.AI.OnlineEvals.Update do
  @moduledoc "Op `ai_online_evals.update` (04 §15.3)."
  alias Ket.AI.Evals
  alias Ket.Ops.AI.Eval
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiOnlineEvalsUpdateInput",
      type: :object,
      properties:
        Eval.env()
        |> Map.merge(Eval.online_fields())
        |> Map.put(:id, %Schema{type: :string, description: "Online eval id (`evo_...`)"}),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_online_evals.update",
    summary: "Update an AI online eval",
    description:
      "Changes an online eval's name, evaluators, sample rate, model filter or enabled flag.",
    permission: "ai:write",
    scope: :environment,
    input: Input,
    output: Eval.Online,
    http: {:patch, "/api/v1/environments/:env_id/ai/online-evals/:id"},
    risk: :write,
    toolset: :ai,
    confirm: :production,
    examples: [
      %{
        input: %{env_id: Eval.id("env"), id: Eval.id("evo"), enabled: false},
        output: Eval.online_example(%{enabled: false}),
        note: "pause"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs =
      input
      |> Map.take([:name, :evaluators, :sample_rate, :models, :enabled])
      |> Map.reject(fn {_, v} -> is_nil(v) end)

    with {:ok, {o, old}} <- Evals.update_online(opts[:target], input.id, attrs),
         do: {:ok, Eval.online(o), Eval.changes(Eval.online(o), Eval.online(old))}
  end
end

defmodule Ket.Ops.AI.OnlineEvals.Delete do
  @moduledoc "Op `ai_online_evals.delete` (04 §15.3)."
  alias Ket.AI.Evals
  alias Ket.Ops.AI.Eval
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiOnlineEvalsDeleteInput",
      type: :object,
      properties:
        Map.put(Eval.env(), :id, %Schema{type: :string, description: "Online eval id (`evo_...`)"}),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_online_evals.delete",
    summary: "Delete an AI online eval",
    description:
      "Stops and removes an online eval; its result rows stay until they expire (90 days).",
    permission: "ai:write",
    scope: :environment,
    input: Input,
    output: Eval.Online,
    http: {:delete, "/api/v1/environments/:env_id/ai/online-evals/:id"},
    risk: :destructive,
    toolset: :ai,
    confirm: :destructive,
    undo: :irreversible,
    examples: [
      %{
        input: %{env_id: Eval.id("env"), id: Eval.id("evo")},
        output: Eval.online_example(),
        note: "delete"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, o} <- Evals.delete_online(opts[:target].env_id, input.id),
         do: {:ok, Eval.online(o), %{id: [o.id, nil]}}
  end
end
