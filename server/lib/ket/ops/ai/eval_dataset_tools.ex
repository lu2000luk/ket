# Eval dataset tools (04 §15.3, as built Milestone F, owner item 3g): Hugging Face preview and import, preprocess
# through the dataset.preprocess hook, and export as a download (`Ket.AI.Evals.Datasets`).

defmodule Ket.Ops.AI.EvalDatasets.Tools do
  @moduledoc false
  alias OpenApiSpex.Schema

  def mapping,
    do: %Schema{
      type: :object,
      description:
        "Hugging Face columns per item field: input (one user message) or messages (a list of {role, content} or " <>
          "{from, value}), expected, variables (prompt variables) and metadata (column names)",
      properties: %{
        input: %Schema{type: :string, nullable: true},
        messages: %Schema{type: :string, nullable: true},
        expected: %Schema{type: :string, nullable: true},
        variables: %Schema{type: :array, items: %Schema{type: :string}, maxItems: 50},
        metadata: %Schema{type: :array, items: %Schema{type: :string}, maxItems: 50}
      },
      additionalProperties: false
    }

  def hf_dataset,
    do: %Schema{
      type: :string,
      maxLength: 200,
      description: "Hugging Face dataset id, e.g. openai/gsm8k"
    }

  def token_secret,
    do: %Schema{
      type: :string,
      maxLength: 64,
      description:
        "name of a project secret holding a Hugging Face token (this environment's value): private and gated " <>
          "datasets, higher rate limits"
    }

  def mapping_example,
    do: %{input: "question", messages: nil, expected: "answer", variables: [], metadata: []}

  # a token secret's value leaves the install (sent to Hugging Face), so using one needs secrets:read
  def token_allowed(actor, input, target) do
    if is_nil(Map.get(input, :token_secret)) or Ket.Authz.can?(actor, "secrets:read", target),
      do: :ok,
      else: {:error, Ket.Error.new(:forbidden, "token_secret needs secrets:read")}
  end
end

defmodule Ket.Ops.AI.EvalDatasets.HfPreview do
  @moduledoc "Op `ai_eval_datasets.hf_preview` (04 §15.3)."
  alias Ket.AI.Evals.Datasets
  alias Ket.Ops.AI.Eval
  alias Ket.Ops.AI.EvalDatasets.Tools
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiEvalDatasetsHfPreviewInput",
      type: :object,
      properties:
        Map.merge(Eval.env(), %{
          hf_dataset: Tools.hf_dataset(),
          config: %Schema{type: :string, maxLength: 200, description: "default: the first config"},
          split: %Schema{
            type: :string,
            maxLength: 200,
            description: "default: test, else validation, else train, else the first"
          },
          token_secret: Tools.token_secret()
        }),
      required: [:env_id, :hf_dataset],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiEvalDatasetsHfPreviewOutput",
      type: :object,
      properties: %{
        hf_dataset: %Schema{type: :string},
        splits: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{config: %Schema{type: :string}, split: %Schema{type: :string}}
          }
        },
        config: %Schema{type: :string},
        split: %Schema{type: :string},
        features: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{name: %Schema{type: :string}, type: %Schema{type: :string}}
          }
        },
        rows: %Schema{
          type: :array,
          items: %Schema{type: :object, additionalProperties: true},
          description: "up to 5 sample rows (long text cut at 2000 characters)"
        },
        num_rows: %Schema{type: :integer, nullable: true},
        mapping: Tools.mapping(),
        public: %Schema{type: :boolean, description: "readable without a token"}
      }
    })
  end

  use Ket.Op,
    name: "ai_eval_datasets.hf_preview",
    summary: "Preview a Hugging Face dataset",
    description: """
    Looks at a Hugging Face dataset before an import (dataset viewer API): its configs and splits, the columns of
    one split with their types, 5 sample rows, the row count and a suggested column mapping (input or messages,
    expected, scalar columns as metadata). Pass the mapping, adjusted, to ai_eval_datasets.hf_import.
    """,
    permission: "ai:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/ai/hf-datasets/preview"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{env_id: Eval.id("env"), hf_dataset: "openai/gsm8k"},
        output: %{
          hf_dataset: "openai/gsm8k",
          splits: [%{config: "main", split: "train"}, %{config: "main", split: "test"}],
          config: "main",
          split: "test",
          features: [%{name: "question", type: "string"}, %{name: "answer", type: "string"}],
          rows: [
            %{"question" => "Janet's ducks lay 16 eggs per day...", "answer" => "... #### 18"}
          ],
          num_rows: 1319,
          mapping: Tools.mapping_example(),
          public: true
        },
        note: "a public dataset"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with :ok <- Tools.token_allowed(actor, input, opts[:target]),
         do:
           Datasets.hf_preview(
             opts[:target],
             Map.take(input, [:hf_dataset, :config, :split, :token_secret])
           )
  end
end

defmodule Ket.Ops.AI.EvalDatasets.HfImport do
  @moduledoc "Op `ai_eval_datasets.hf_import` (04 §15.3)."
  alias Ket.AI.Evals.Datasets
  alias Ket.Ops.AI.Eval
  alias Ket.Ops.AI.EvalDatasets.Tools
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiEvalDatasetsHfImportInput",
      type: :object,
      properties:
        Eval.env()
        |> Map.merge(Eval.dataset_ref())
        |> Map.merge(%{
          hf_dataset: Tools.hf_dataset(),
          config: %Schema{type: :string, maxLength: 200},
          split: %Schema{type: :string, maxLength: 200},
          mapping: Tools.mapping(),
          limit: %Schema{
            type: :integer,
            minimum: 1,
            maximum: 10_000,
            description: "rows to take (default 1000)"
          },
          offset: %Schema{type: :integer, minimum: 0, description: "first row (default 0)"},
          sample: %Schema{
            type: :string,
            enum: ["first", "random"],
            description:
              "first: rows from offset in order (default); random: a seeded random sample past offset"
          },
          seed: %Schema{
            type: :integer,
            minimum: 0,
            description: "random sample seed (default: a new one)"
          },
          token_secret: Tools.token_secret()
        }),
      required: [:env_id, :dataset, :hf_dataset, :config, :split, :mapping],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_eval_datasets.hf_import",
    summary: "Import a Hugging Face dataset",
    description: """
    Appends rows of a Hugging Face dataset split to an eval dataset in the background: the first `limit` rows
    from `offset`, or a random sample. Each row becomes an item through `mapping` (get one from
    ai_eval_datasets.hf_preview); rows that make no valid item are skipped. One job per dataset at a time; poll
    ai_eval_datasets.get for `job` (status, done, added, skipped). The dataset's `origin` then names the source.
    """,
    permission: "ai:write",
    scope: :environment,
    input: Input,
    output: Eval.Dataset,
    http: {:post, "/api/v1/environments/:env_id/ai/eval-datasets/:dataset/hf-import"},
    risk: :write,
    toolset: :ai,
    long_running: true,
    examples: [
      %{
        input: %{
          env_id: Eval.id("env"),
          dataset: "gsm8k",
          hf_dataset: "openai/gsm8k",
          config: "main",
          split: "test",
          mapping: Tools.mapping_example(),
          limit: 200,
          sample: "random"
        },
        output: Eval.dataset_example(%{item_count: 0, job: Eval.job_example("hf_import")}),
        note: "200 random test questions"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    attrs =
      input
      |> Map.take([:hf_dataset, :config, :split, :limit, :offset, :sample, :seed, :token_secret])
      |> Map.put(:mapping, Eval.strings(input.mapping))

    with :ok <- Tools.token_allowed(actor, input, opts[:target]),
         {:ok, d} <- Datasets.hf_import(opts[:target], input.dataset, attrs),
         do:
           {:ok, Eval.dataset(d),
            %{hf_dataset: [nil, input.hf_dataset], split: [nil, "#{input.config}/#{input.split}"]}}
  end
end

defmodule Ket.Ops.AI.EvalDatasets.Preprocess do
  @moduledoc "Op `ai_eval_datasets.preprocess` (04 §15.3)."
  alias Ket.AI.Evals.Datasets
  alias Ket.Ops.AI.Eval
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiEvalDatasetsPreprocessInput",
      type: :object,
      properties:
        Eval.env()
        |> Map.merge(Eval.dataset_ref())
        |> Map.merge(%{
          script: %Schema{
            type: :string,
            maxLength: 64,
            description: "slug of the deployed script whose dataset.preprocess hook runs"
          },
          batch_size: %Schema{
            type: :integer,
            minimum: 1,
            maximum: 200,
            description: "entries per call (default 50)"
          },
          dry_run: %Schema{type: :boolean, description: "run on a sample and write nothing"},
          sample: %Schema{
            type: :integer,
            minimum: 1,
            maximum: 200,
            description: "dry run: first n items (default 10)"
          },
          target_slug: %Schema{
            type: :string,
            pattern: "^[a-z0-9][a-z0-9_-]{0,63}$",
            description: "the new dataset (default <slug>-v2, the next free)"
          },
          target_name: %Schema{type: :string, minLength: 1, maxLength: 200},
          args: %Schema{
            type: :object,
            additionalProperties: true,
            description: "passed to the hook as ctx.args"
          }
        }),
      required: [:env_id, :dataset, :script],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiEvalDatasetsPreprocessOutput",
      type: :object,
      properties: %{
        dataset: %Schema{
          allOf: [Eval.Dataset],
          nullable: true,
          description: "the new dataset (not on a dry run)"
        },
        before: %Schema{
          type: :array,
          items: %Schema{type: :object, additionalProperties: true},
          description: "dry run: the sample in the import format"
        },
        after: %Schema{
          type: :array,
          items: %Schema{type: :object, additionalProperties: true},
          description: "dry run: what the hook returned"
        }
      }
    })
  end

  use Ket.Op,
    name: "ai_eval_datasets.preprocess",
    summary: "Preprocess an AI eval dataset with a script",
    description: """
    Sends a dataset's items in batches (1 to 200) to the dataset.preprocess hook of one deployed script, which
    returns each batch transformed: map, filter or split. dry_run: true runs the first `sample` items and returns
    them before and after, writing nothing. Otherwise the result goes to a new dataset (target_slug, default
    <slug>-v2) filled in the background: poll ai_eval_datasets.get on it for `job`. Entries use the import format
    ({input | messages, variables?, expected?, metadata?}). Write the hook in the scratchpad first.
    """,
    permission: "ai:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/ai/eval-datasets/:dataset/preprocess"},
    risk: :write,
    toolset: :ai,
    dry_run: true,
    long_running: true,
    examples: [
      %{
        input: %{
          env_id: Eval.id("env"),
          dataset: "gsm8k",
          script: "clean-gsm8k",
          dry_run: true,
          sample: 1
        },
        output: %{
          dataset: nil,
          before: [
            %{"id" => Eval.id("dsi"), "input" => "Janet's ducks...", "expected" => "... #### 18"}
          ],
          after: [%{"input" => "Janet's ducks...", "expected" => "18"}]
        },
        note: "dry run: keep only the final number of the answer"
      },
      %{
        input: %{env_id: Eval.id("env"), dataset: "gsm8k", script: "clean-gsm8k", batch_size: 100},
        output: %{
          dataset:
            Eval.dataset_example(%{
              slug: "gsm8k-v2",
              name: "gsm8k (preprocessed)",
              item_count: 0,
              origin: %{
                "kind" => "preprocess",
                "from" => Eval.id("dst"),
                "from_slug" => "gsm8k",
                "script" => "clean-gsm8k"
              },
              job: Eval.job_example("preprocess")
            }),
          before: [],
          after: []
        },
        note: "apply into gsm8k-v2"
      }
    ]

  @impl true
  def prepare(_actor, %{dry_run: true} = input, opts) do
    with {:ok, out} <- Datasets.preprocess(opts[:target], input.dataset, attrs(input)),
         do: {:ok, Keyword.put(opts, :dry, out)}
  end

  def prepare(_actor, _input, opts), do: {:ok, opts}

  @impl true
  def run(_actor, %{dry_run: true} = input, opts) do
    with {:ok, out} <- dry(opts[:dry], input, opts),
         do: {:ok, %{dataset: nil, before: out.before, after: out.after}, :unchanged}
  end

  def run(_actor, input, opts) do
    with {:ok, d} <- Datasets.preprocess(opts[:target], input.dataset, attrs(input)),
         do:
           {:ok, %{dataset: Eval.dataset(d), before: [], after: []},
            %{dataset: [nil, d.slug], script: [nil, input.script]}}
  end

  # prepare/3 is skipped inside an outer transaction
  defp dry(nil, input, opts), do: Datasets.preprocess(opts[:target], input.dataset, attrs(input))
  defp dry(out, _input, _opts), do: {:ok, out}

  defp attrs(input) do
    input
    |> Map.take([:script, :batch_size, :dry_run, :sample, :target_slug, :target_name])
    |> Map.put(:args, input.args && Eval.strings(input.args))
  end
end

defmodule Ket.Ops.AI.EvalDatasets.Export do
  @moduledoc "Op `ai_eval_datasets.export` (04 §15.3)."
  alias Ket.AI.Evals.Datasets
  alias Ket.Ops.AI.Eval
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiEvalDatasetsExportInput",
      type: :object,
      properties:
        Eval.project()
        |> Map.merge(Eval.dataset_ref())
        |> Map.put(:format, %Schema{
          type: :string,
          enum: ["jsonl", "csv", "huggingface"],
          description: "huggingface: the public source dataset's parquet files"
        }),
      required: [:project_id, :dataset, :format],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiEvalDatasetsExportOutput",
      type: :object,
      properties: %{
        format: %Schema{type: :string},
        url: %Schema{
          type: :string,
          description: "the download (jsonl, csv) or the dataset's Hugging Face page"
        },
        expires_at: %Schema{type: :string, format: :"date-time", nullable: true},
        items: %Schema{type: :integer},
        files: %Schema{
          type: :array,
          nullable: true,
          items: %Schema{
            type: :object,
            properties: %{
              url: %Schema{type: :string},
              size: %Schema{type: :integer, nullable: true}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "ai_eval_datasets.export",
    summary: "Export an AI eval dataset",
    description: """
    A download of a dataset's items in the import format: jsonl (one {input | messages, variables?, expected?,
    metadata?} per line) or csv (input, messages, variables, expected, metadata), a signed link valid one hour
    (the link is the credential). huggingface: for a dataset imported from a public Hugging Face dataset, that
    split's parquet files. Transform the file elsewhere, then import it with ai_eval_datasets.import.
    """,
    permission: "ai:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/projects/:project_id/ai/eval-datasets/:dataset/export"},
    risk: :read,
    audit_read: true,
    toolset: :ai,
    examples: [
      %{
        input: %{project_id: Eval.id("prj"), dataset: "support-tickets", format: "jsonl"},
        output: %{
          format: "jsonl",
          url: "https://ket.example.com/api/v1/objects/eyJr...",
          expires_at: "2026-03-01T11:00:00.000Z",
          items: 120,
          files: nil
        },
        note: "JSONL download"
      }
    ]

  @impl true
  def run(_actor, input, opts), do: Datasets.export(opts[:target], input.dataset, input.format)
end
