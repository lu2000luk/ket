defmodule Ket.Ops.AI.FileSchemas do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  @env "env_01h455vb4pex5vsknk084sn02q"
  @file_id "file_01h455vb4pex5vsknk084sn02q"
  @batch_id "batch_01h455vb4pex5vsknk084sn02q"

  def ids, do: %{env_id: @env, file_id: @file_id, batch_id: @batch_id}

  def env, do: %Schema{type: :string, description: "Environment id (`env_...`)"}

  # the members' view: a member (`ai:*` permission) sees every file and batch of the environment
  def owner, do: %{kind: :member, key_id: nil}

  def scope(target),
    do: %{org_id: target.org_id, project_id: target.project_id, env_id: target.env_id}

  def file_example(extra \\ %{}),
    do:
      Map.merge(
        %{
          "id" => @file_id,
          "object" => "file",
          "bytes" => 120,
          "created_at" => 1_772_359_200,
          "expires_at" => nil,
          "filename" => "requests.jsonl",
          "purpose" => "batch",
          "status" => "processed",
          "status_details" => nil
        },
        extra
      )

  def batch_example(extra \\ %{}),
    do:
      Map.merge(
        %{
          "id" => @batch_id,
          "object" => "batch",
          "endpoint" => "/v1/chat/completions",
          "model" => "smart",
          "errors" => nil,
          "input_file_id" => @file_id,
          "completion_window" => "24h",
          "status" => "in_progress",
          "output_file_id" => nil,
          "error_file_id" => nil,
          "created_at" => 1_772_359_200,
          "in_progress_at" => 1_772_359_200,
          "expires_at" => 1_772_445_600,
          "finalizing_at" => nil,
          "completed_at" => nil,
          "failed_at" => nil,
          "expired_at" => nil,
          "cancelling_at" => nil,
          "cancelled_at" => nil,
          "request_counts" => %{"total" => 2, "completed" => 0, "failed" => 0},
          "metadata" => %{},
          "usage" => %{"input_tokens" => 0, "output_tokens" => 0, "total_tokens" => 0},
          "ket" => %{
            "provider_id" => "prv_01h455vb4pex5vsknk084sn02q",
            "upstream_model" => "gpt-5-mini",
            "mode" => "native",
            "est_cost_micros" => 1200,
            "cost_micros" => nil
          }
        },
        extra
      )
end

defmodule Ket.Ops.AI.AiFile do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  @nint %Schema{type: :integer, nullable: true}

  OpenApiSpex.schema(%{
    title: "AiFile",
    type: :object,
    description: "a file of the AI Files API (04 §25.6), OpenAI's file object",
    properties: %{
      id: %Schema{type: :string},
      object: %Schema{type: :string},
      bytes: %Schema{type: :integer},
      created_at: %Schema{type: :integer, description: "unix seconds"},
      expires_at: @nint,
      filename: %Schema{type: :string},
      purpose: %Schema{type: :string},
      status: %Schema{type: :string},
      status_details: %Schema{type: :string, nullable: true}
    }
  })
end

defmodule Ket.Ops.AI.AiBatch do
  @moduledoc false
  require OpenApiSpex
  alias Ket.AI.Batch
  alias OpenApiSpex.Schema

  @nint %Schema{type: :integer, nullable: true}
  @nstr %Schema{type: :string, nullable: true}

  OpenApiSpex.schema(%{
    title: "AiBatch",
    type: :object,
    description:
      "a batch of the AI Batch API (04 §25.6), OpenAI's batch object plus Ket's `ket` details",
    properties: %{
      id: %Schema{type: :string},
      object: %Schema{type: :string},
      endpoint: %Schema{type: :string},
      model: %Schema{type: :string},
      errors: %Schema{type: :object, nullable: true, additionalProperties: true},
      input_file_id: %Schema{type: :string},
      completion_window: %Schema{type: :string},
      status: %Schema{
        type: :string,
        enum: Enum.map(Batch.statuses(), &Atom.to_string/1)
      },
      output_file_id: @nstr,
      error_file_id: @nstr,
      created_at: %Schema{type: :integer},
      in_progress_at: @nint,
      expires_at: %Schema{type: :integer},
      finalizing_at: @nint,
      completed_at: @nint,
      failed_at: @nint,
      expired_at: @nint,
      cancelling_at: @nint,
      cancelled_at: @nint,
      request_counts: %Schema{
        type: :object,
        additionalProperties: %Schema{type: :integer},
        description: "total, completed, failed"
      },
      metadata: %Schema{type: :object, additionalProperties: %Schema{type: :string}},
      usage: %Schema{
        type: :object,
        additionalProperties: %Schema{type: :integer},
        description: "summed item tokens at completion"
      },
      ket: %Schema{
        type: :object,
        properties: %{
          provider_id: %Schema{type: :string},
          upstream_model: %Schema{type: :string},
          mode: %Schema{type: :string, enum: ["native", "emulated"]},
          est_cost_micros: %Schema{type: :integer},
          cost_micros: @nint
        }
      }
    }
  })
end

defmodule Ket.Ops.AI.Files.List do
  @moduledoc "Op `ai_files.list` (04 §25.6)."
  alias Ket.AI.Files
  alias Ket.Ops.AI.{AiFile, FileSchemas}
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiFilesListInput",
      type: :object,
      properties:
        Map.merge(
          %{
            env_id: FileSchemas.env(),
            purpose: %Schema{type: :string, description: "only files of this purpose"}
          },
          Page.input()
        ),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiFilesListOutput",
      type: :object,
      properties: %{files: %Schema{type: :array, items: AiFile}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "ai_files.list",
    summary: "List AI files",
    description: """
    Lists the files of the environment's AI Files API (04 §25.6): batch inputs, batch outputs Ket wrote, and uploads
    for vision or user data, newest first. `purpose` narrows to one purpose. Paged with `limit` (default 50) and
    `after`.
    """,
    permission: "ai:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/ai/files"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{env_id: FileSchemas.ids().env_id},
        output: %{files: [FileSchemas.file_example()], next: nil},
        note: "every file"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {rows, next}} <-
           Files.page(opts[:target].env_id, input.purpose, Page.opts(input)),
         do: {:ok, %{files: Enum.map(rows, &Files.view/1), next: next}}
  end
end

defmodule Ket.Ops.AI.Files.Get do
  @moduledoc "Op `ai_files.get` (04 §25.6)."
  alias Ket.AI.Files
  alias Ket.Ops.AI.{AiFile, FileSchemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiFilesGetInput",
      type: :object,
      properties: %{
        env_id: FileSchemas.env(),
        file_id: %Schema{type: :string, description: "file id (`file_...`)"}
      },
      required: [:env_id, :file_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_files.get",
    summary: "Get an AI file",
    description:
      "One file of the AI Files API (04 §25.6): name, size, purpose and expiry, not its content.",
    permission: "ai:read",
    scope: :environment,
    input: Input,
    output: AiFile,
    http: {:get, "/api/v1/environments/:env_id/ai/files/:file_id"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{env_id: FileSchemas.ids().env_id, file_id: FileSchemas.ids().file_id},
        output: FileSchemas.file_example(),
        note: "one file"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, f} <- Files.get(opts[:target].env_id, input.file_id, FileSchemas.owner()),
         do: {:ok, Files.view(f)}
  end
end

defmodule Ket.Ops.AI.Files.Create do
  @moduledoc "Op `ai_files.create` (04 §25.6)."
  alias Ket.AI.Files
  alias Ket.Ops.AI.{AiFile, FileSchemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiFilesCreateInput",
      type: :object,
      properties: %{
        env_id: FileSchemas.env(),
        filename: %Schema{type: :string, minLength: 1, maxLength: 255},
        purpose: %Schema{type: :string, enum: Files.purposes()},
        content: %Schema{
          type: :string,
          maxLength: 8_388_608,
          description: "the file content (UTF-8 text, or base64 with encoding base64)"
        },
        encoding: %Schema{type: :string, enum: ["utf8", "base64"], description: "default utf8"},
        expires_after_seconds: %Schema{
          type: :integer,
          minimum: 3600,
          maximum: 2_592_000,
          description: "delete the file this long after creation (default: the env's retention)"
        }
      },
      required: [:env_id, :filename, :purpose, :content],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_files.create",
    summary: "Upload an AI file",
    description: """
    Stores a file in the environment's AI Files API (04 §25.6), as `POST /ai/v1/files` does for keys: a `batch` file
    (JSONL, one `{custom_id, method: "POST", url, body}` request per line, validated now) is the input of
    ai_batches.create. Content up to 8 MB inline (text, or base64 with `encoding: base64`).
    """,
    permission: "ai:write",
    scope: :environment,
    input: Input,
    output: AiFile,
    http: {:post, "/api/v1/environments/:env_id/ai/files"},
    risk: :write,
    toolset: :ai,
    undo: {:inverse, "ai_files.delete"},
    examples: [
      %{
        input: %{
          env_id: FileSchemas.ids().env_id,
          filename: "requests.jsonl",
          purpose: "batch",
          content:
            ~s({"custom_id":"a","method":"POST","url":"/v1/chat/completions","body":{"model":"smart","messages":[]}})
        },
        output: FileSchemas.file_example(),
        note: "a one-request batch file"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    t = opts[:target]

    data =
      if input.encoding == "base64",
        do: Base.decode64(input.content, ignore: :whitespace),
        else: {:ok, input.content}

    with {:ok, data} <- data_ok(data),
         {:ok, f} <-
           Files.create(FileSchemas.scope(t), FileSchemas.owner(), data, %{
             purpose: input.purpose,
             filename: input.filename,
             content_type: nil,
             expires_after:
               input.expires_after_seconds &&
                 %{"anchor" => "created_at", "seconds" => input.expires_after_seconds}
           }) do
      {:ok, Files.view(f), %{file: [nil, f.id], purpose: [nil, f.purpose]}}
    end
  end

  defp data_ok({:ok, d}), do: {:ok, d}
  defp data_ok(:error), do: {:error, Ket.Error.new(:invalid_input, "content is not base64")}
end

defmodule Ket.Ops.AI.Files.Delete do
  @moduledoc "Op `ai_files.delete` (04 §25.6)."
  alias Ket.AI.Files
  alias Ket.Ops.AI.{AiFile, FileSchemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiFilesDeleteInput",
      type: :object,
      properties: %{
        env_id: FileSchemas.env(),
        file_id: %Schema{type: :string, description: "file id (`file_...`)"}
      },
      required: [:env_id, :file_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_files.delete",
    summary: "Delete an AI file",
    description:
      "Deletes a file of the AI Files API (04 §25.6) and its stored bytes. A batch reading it as input then fails.",
    permission: "ai:write",
    scope: :environment,
    input: Input,
    output: AiFile,
    http: {:delete, "/api/v1/environments/:env_id/ai/files/:file_id"},
    risk: :destructive,
    toolset: :ai,
    confirm: :destructive,
    undo: :irreversible,
    examples: [
      %{
        input: %{env_id: FileSchemas.ids().env_id, file_id: FileSchemas.ids().file_id},
        output: FileSchemas.file_example(),
        note: "remove a file"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, f} <-
           Files.delete(opts[:target].env_id, input.file_id, FileSchemas.owner()),
         do: {:ok, Files.view(f), %{file: [f.id, nil]}}
  end
end

defmodule Ket.Ops.AI.Batches.List do
  @moduledoc "Op `ai_batches.list` (04 §25.6)."
  alias Ket.AI.{Batch, Batches}
  alias Ket.Ops.AI.{AiBatch, FileSchemas}
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiBatchesListInput",
      type: :object,
      properties:
        Map.merge(
          %{
            env_id: FileSchemas.env(),
            status: %Schema{
              type: :string,
              enum: Enum.map(Batch.statuses(), &Atom.to_string/1)
            }
          },
          Page.input()
        ),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiBatchesListOutput",
      type: :object,
      properties: %{batches: %Schema{type: :array, items: AiBatch}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "ai_batches.list",
    summary: "List AI batches",
    description: """
    Lists the environment's AI batches (04 §25.6), newest first, with status, request counts, output and error
    file ids, and Ket's mode (native provider batch or emulated) and cost. `status` narrows the list. Paged with
    `limit` (default 50) and `after`.
    """,
    permission: "ai:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/ai/batches"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{env_id: FileSchemas.ids().env_id, status: "in_progress"},
        output: %{batches: [FileSchemas.batch_example()], next: nil},
        note: "running batches"
      }
    ]

  @statuses Map.new(Batch.statuses(), &{Atom.to_string(&1), &1})

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {rows, next}} <-
           Batches.page(opts[:target].env_id, @statuses[input.status], Page.opts(input)),
         do: {:ok, %{batches: Enum.map(rows, &Batches.view/1), next: next}}
  end
end

defmodule Ket.Ops.AI.Batches.Get do
  @moduledoc "Op `ai_batches.get` (04 §25.6)."
  alias Ket.AI.Batches
  alias Ket.Ops.AI.{AiBatch, FileSchemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiBatchesGetInput",
      type: :object,
      properties: %{
        env_id: FileSchemas.env(),
        batch_id: %Schema{type: :string, description: "batch id (`batch_...`)"}
      },
      required: [:env_id, :batch_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_batches.get",
    summary: "Get an AI batch",
    description: """
    One AI batch (04 §25.6): status, timestamps, request counts, the output and error file ids (read them with
    ai_files.get or `GET /ai/v1/files/{id}/content`), summed usage and cost.
    """,
    permission: "ai:read",
    scope: :environment,
    input: Input,
    output: AiBatch,
    http: {:get, "/api/v1/environments/:env_id/ai/batches/:batch_id"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{env_id: FileSchemas.ids().env_id, batch_id: FileSchemas.ids().batch_id},
        output: FileSchemas.batch_example(),
        note: "one batch"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, b} <-
           Batches.get(opts[:target].env_id, input.batch_id, FileSchemas.owner()),
         do: {:ok, Batches.view(b)}
  end
end

defmodule Ket.Ops.AI.Batches.Create do
  @moduledoc "Op `ai_batches.create` (04 §25.6)."
  alias Ket.AI.{Batches, Snapshot}
  alias Ket.Ops.AI.{AiBatch, FileSchemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiBatchesCreateInput",
      type: :object,
      properties: %{
        env_id: FileSchemas.env(),
        input_file_id: %Schema{type: :string, description: "a `batch` file (`file_...`)"},
        endpoint: %Schema{type: :string, enum: Enum.sort(Batches.endpoints())},
        completion_window: %Schema{type: :string, enum: ["24h"]},
        model: %Schema{
          type: :string,
          description:
            "alias or `<slug>/<model>` for every request (default: the lines' body.model)"
        },
        metadata: %Schema{type: :object, additionalProperties: %Schema{type: :string}}
      },
      required: [:env_id, :input_file_id, :endpoint],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_batches.create",
    summary: "Start an AI batch",
    description: """
    Starts a batch over a `batch` file (04 §25.6), as `POST /ai/v1/batches`: every line goes to the model's target,
    through the provider's own batch API when it has one (OpenAI with supports_batch, Anthropic Message Batches,
    Gemini batch mode), else emulated by Ket one request at a time. Results arrive as output and error files; one
    AI request row per item is written when the batch completes. Line bodies are in the endpoint's format.
    """,
    permission: "ai:write",
    scope: :environment,
    input: Input,
    output: AiBatch,
    http: {:post, "/api/v1/environments/:env_id/ai/batches"},
    risk: :write,
    toolset: :ai,
    undo: {:inverse, "ai_batches.cancel"},
    examples: [
      %{
        input: %{
          env_id: FileSchemas.ids().env_id,
          input_file_id: FileSchemas.ids().file_id,
          endpoint: "/v1/chat/completions"
        },
        output: FileSchemas.batch_example(),
        note: "a chat batch"
      }
    ]

  # the provider call happens before the Op's transaction (inside an outer one, in run/3)
  @impl true
  def prepare(_actor, input, opts) do
    with {:ok, b} <- create(input, opts), do: {:ok, Keyword.put(opts, :batch, b)}
  end

  @impl true
  def run(_actor, input, opts) do
    with {:ok, b} <- if(opts[:batch], do: {:ok, opts[:batch]}, else: create(input, opts)),
         do:
           {:ok, Batches.view(b), %{batch: [nil, b.id], status: [nil, Atom.to_string(b.status)]}}
  end

  defp create(input, opts) do
    t = opts[:target]

    params =
      %{
        "input_file_id" => input.input_file_id,
        "endpoint" => input.endpoint,
        "completion_window" => input.completion_window || "24h",
        "model" => input.model,
        "metadata" => input.metadata
      }

    ctx = %{
      scope: FileSchemas.scope(t),
      owner: FileSchemas.owner(),
      snap: Snapshot.get(t.env_id)
    }

    Batches.create(ctx, params)
  end
end

defmodule Ket.Ops.AI.Batches.Cancel do
  @moduledoc "Op `ai_batches.cancel` (04 §25.6)."
  alias Ket.AI.Batches
  alias Ket.Ops.AI.{AiBatch, FileSchemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiBatchesCancelInput",
      type: :object,
      properties: %{
        env_id: FileSchemas.env(),
        batch_id: %Schema{type: :string, description: "batch id (`batch_...`)"}
      },
      required: [:env_id, :batch_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_batches.cancel",
    summary: "Cancel an AI batch",
    description: """
    Stops a running AI batch (04 §25.6): the provider is asked to cancel (native batches), the batch goes to
    cancelling and then cancelled, with the items that finished in its output and error files. A finished batch is
    returned unchanged.
    """,
    permission: "ai:write",
    scope: :environment,
    input: Input,
    output: AiBatch,
    http: {:post, "/api/v1/environments/:env_id/ai/batches/:batch_id/cancel"},
    risk: :destructive,
    toolset: :ai,
    confirm: :destructive,
    undo: :irreversible,
    examples: [
      %{
        input: %{env_id: FileSchemas.ids().env_id, batch_id: FileSchemas.ids().batch_id},
        output:
          FileSchemas.batch_example(%{"status" => "cancelling", "cancelling_at" => 1_772_360_000}),
        note: "stop a batch"
      }
    ]

  @impl true
  def prepare(_actor, input, opts) do
    with {:ok, b} <- cancel(input, opts), do: {:ok, Keyword.put(opts, :batch, b)}
  end

  @impl true
  def run(_actor, input, opts) do
    with {:ok, b} <- if(opts[:batch], do: {:ok, opts[:batch]}, else: cancel(input, opts)),
         do: {:ok, Batches.view(b), %{status: [nil, Atom.to_string(b.status)]}}
  end

  defp cancel(input, opts),
    do: Batches.cancel(opts[:target].env_id, input.batch_id, FileSchemas.owner())
end
