defmodule Ket.Ops.AI.Job do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  @statuses Enum.map(Ket.AI.Job.statuses(), &to_string/1)

  OpenApiSpex.schema(%{
    title: "AiJob",
    type: :object,
    description: "a video generation job (04 §24.4); id is the request's air_ id",
    properties: %{
      id: %Schema{type: :string},
      env_id: %Schema{type: :string},
      kind: %Schema{type: :string, enum: ["video"]},
      status: %Schema{type: :string, enum: @statuses},
      model: %Schema{type: :string, nullable: true, description: "the name the client asked for"},
      alias_id: %Schema{type: :string, nullable: true},
      provider_id: %Schema{type: :string},
      upstream_model: %Schema{type: :string},
      upstream_job_id: %Schema{type: :string, nullable: true},
      key_id: %Schema{type: :string},
      key_kind: %Schema{type: :string, enum: ["sk", "vk"]},
      progress: %Schema{type: :integer, nullable: true},
      params: %Schema{
        type: :object,
        additionalProperties: true,
        description: "the request params (no media, no callback_url)"
      },
      callback_url: %Schema{type: :string, nullable: true},
      est_cost_micros: %Schema{
        type: :integer,
        description: "reserved against budgets while open"
      },
      cost_micros: %Schema{type: :integer, nullable: true},
      usage: %Schema{type: :object, additionalProperties: true, nullable: true},
      outputs: %Schema{
        type: :array,
        items: %Schema{
          type: :object,
          properties: %{
            index: %Schema{type: :integer},
            mime: %Schema{type: :string, nullable: true},
            bytes: %Schema{type: :integer, nullable: true},
            stored: %Schema{type: :boolean},
            not_stored: %Schema{type: :string, nullable: true}
          }
        }
      },
      error: %Schema{type: :object, additionalProperties: true, nullable: true},
      attempts: %Schema{type: :integer},
      polls: %Schema{type: :integer},
      inserted_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"},
      completed_at: %Schema{type: :string, format: :"date-time", nullable: true},
      expires_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @doc false
  def view(j),
    do: %{
      id: j.id,
      env_id: j.env_id,
      kind: to_string(j.kind),
      status: to_string(j.status),
      model: j.model,
      alias_id: j.alias_id,
      provider_id: j.provider_id,
      upstream_model: j.upstream_model,
      upstream_job_id: j.upstream_job_id,
      key_id: j.key_id,
      key_kind: to_string(j.key_kind),
      progress: j.progress,
      params: j.params || %{},
      callback_url: j.callback_url,
      est_cost_micros: j.est_cost_micros,
      cost_micros: j.cost_micros,
      usage: j.usage,
      outputs:
        for(
          o <- j.outputs || [],
          do: %{
            index: o["index"],
            mime: o["mime"],
            bytes: o["bytes"],
            stored: is_binary(o["ref"]),
            not_stored: o["not_stored"]
          }
        ),
      error: j.error,
      attempts: j.attempts,
      polls: j.polls,
      inserted_at: j.inserted_at,
      updated_at: j.updated_at,
      completed_at: j.completed_at,
      expires_at: j.expires_at
    }

  @doc false
  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: "air_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          kind: "video",
          status: "completed",
          model: "video",
          alias_id: "mdl_01h455vb4pex5vsknk084sn02q",
          provider_id: "prv_01h455vb4pex5vsknk084sn02q",
          upstream_model: "google/veo-3.1",
          upstream_job_id: "vid_123",
          key_id: "key_01h455vb4pex5vsknk084sn02q",
          key_kind: "sk",
          progress: 100,
          params: %{"prompt" => "a fox in the snow", "duration" => 8, "resolution" => "720p"},
          callback_url: nil,
          est_cost_micros: 1_600_000,
          cost_micros: 1_600_000,
          usage: %{"video_seconds" => 8},
          outputs: [
            %{index: 0, mime: "video/mp4", bytes: 1_048_576, stored: false, not_stored: nil}
          ],
          error: nil,
          attempts: 1,
          polls: 6,
          inserted_at: "2026-03-01T10:00:00.000Z",
          updated_at: "2026-03-01T10:02:00.000Z",
          completed_at: "2026-03-01T10:02:00.000Z",
          expires_at: "2026-03-01T12:00:00.000Z"
        },
        extra
      )
end

defmodule Ket.Ops.AI.Jobs.List do
  @moduledoc "Op `ai_jobs.list` (04 §24.4, §18.1)."
  alias Ket.AI.Job, as: JobRecord
  alias Ket.AI.Videos
  alias Ket.Ops.AI.Job
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiJobsListInput",
      type: :object,
      properties:
        Map.merge(
          %{
            env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
            status: %Schema{
              type: :string,
              enum: Enum.map(JobRecord.statuses(), &to_string/1)
            },
            key_id: %Schema{type: :string, description: "only the jobs of this key (`key_...`)"}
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
      title: "AiJobsListOutput",
      type: :object,
      properties: %{jobs: %Schema{type: :array, items: Job}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "ai_jobs.list",
    summary: "List AI video jobs",
    description: """
    Lists the environment's video generation jobs (04 §24.4), newest first: status (queued, in_progress,
    completed, failed, cancelled, expired), the model and provider, usage, cost and the reserved estimate, outputs
    (stored or at the provider) and the error. `status` and `key_id` narrow the list. Paged, `limit` (default 50)
    and `after`.
    """,
    permission: "ai:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/ai/jobs"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", status: "completed"},
        output: %{jobs: [Job.example()], next: nil},
        note: "the finished jobs"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {rows, next}} <-
           Videos.list(
             opts[:target].env_id,
             [status: input.status, key_id: input.key_id] ++ Page.opts(input)
           ),
         do: {:ok, %{jobs: Enum.map(rows, &Job.view/1), next: next}}
  end
end

defmodule Ket.Ops.AI.Jobs.Get do
  @moduledoc "Op `ai_jobs.get` (04 §24.4, §18.1)."
  alias Ket.AI.Videos
  alias Ket.Ops.AI.Job
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiJobsGetInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        id: %Schema{type: :string, description: "job id = request id (`air_...`)"}
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_jobs.get",
    summary: "Get an AI video job",
    description: """
    One video generation job (04 §24.4) by its id (the request's air_ id): status and progress, the model, provider
    and provider job id, the request params, usage, cost, the reserved estimate, outputs and the error.
    """,
    permission: "ai:read",
    scope: :environment,
    input: Input,
    output: Job,
    http: {:get, "/api/v1/environments/:env_id/ai/jobs/:id"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "air_01h455vb4pex5vsknk084sn02q"},
        output: Job.example(),
        note: "a finished job"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, j} <- Videos.get(opts[:target].env_id, input.id), do: {:ok, Job.view(j)}
  end
end

defmodule Ket.Ops.AI.Jobs.Cancel do
  @moduledoc "Op `ai_jobs.cancel` (04 §24.4, §18.1)."
  alias Ket.AI.Videos
  alias Ket.Ops.AI.Job
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiJobsCancelInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        id: %Schema{type: :string, description: "job id (`air_...`)"},
        delete_outputs: %Schema{
          type: :boolean,
          description: "also delete the stored outputs (default false)"
        }
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_jobs.cancel",
    summary: "Cancel an AI video job",
    description: """
    Cancels a video generation job (04 §24.4) that is still queued or in progress: the provider is asked to cancel
    it, the job ends cancelled, its budget reservation is released and its callback (if any) is sent. A finished
    job is returned unchanged. `delete_outputs: true` also deletes its stored outputs (as DELETE /ai/v1/videos/{id}
    does).
    """,
    permission: "ai:write",
    scope: :environment,
    input: Input,
    output: Job,
    http: {:post, "/api/v1/environments/:env_id/ai/jobs/:id/cancel"},
    risk: :write,
    toolset: :ai,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "air_01h455vb4pex5vsknk084sn02q"},
        output: Job.example(%{status: "cancelled", cost_micros: 0, outputs: []}),
        note: "stop a running job"
      }
    ]

  # the provider call happens outside the write transaction
  @impl true
  def prepare(_actor, input, opts) do
    with {:ok, j} <-
           Videos.cancel(opts[:target].env_id, input.id,
             delete_outputs: input.delete_outputs == true
           ),
         do: {:ok, Keyword.put(opts, :job, j)}
  end

  @impl true
  def run(_actor, input, opts) do
    case opts[:job] || cancel(opts[:target].env_id, input) do
      {:error, _} = e -> e
      j -> {:ok, Job.view(j), %{status: [nil, to_string(j.status)]}}
    end
  end

  # inside an outer transaction prepare/3 is skipped
  defp cancel(env_id, input) do
    case Videos.cancel(env_id, input.id, delete_outputs: input.delete_outputs == true) do
      {:ok, j} -> j
      e -> e
    end
  end
end
