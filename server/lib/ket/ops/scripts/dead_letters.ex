defmodule Ket.Ops.ScriptDeadLetters.List do
  @moduledoc "Op `script_dead_letters.list` (03 §10.2, §18 `scripts.dead_letters.list`)."
  alias Ket.Ops.ScriptHandlers.Schemas
  alias Ket.Scripts.DeadLetters
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.env_input("ScriptDeadLettersListInput", %{
        before: %Schema{
          type: :integer,
          description: "keyset cursor: the `next` of the previous page"
        },
        limit: %Schema{type: :integer, minimum: 1, maximum: 100}
      })
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.object(
        "ScriptDeadLettersListOutput",
        "{dead_letters: [{id, hook, worker, attempts, max_attempts, errors, inserted_at, discarded_at}], next}"
      )
    )
  end

  use Ket.Op,
    name: "script_dead_letters.list",
    summary: "List script dead letters",
    description: """
    Script jobs of the environment that failed every attempt (webhooks.receive, jobs.run, cron and durable hook
    invocations) and were discarded; kept KET_JOB_HISTORY_RETENTION_DAYS (30 by default). Newest first (default 50, at most 100; pass `next` as `before`
    for the next page). Each shows the hook, attempts and the last errors, never the job's payload. Retry with
    script_dead_letters.retry or delete with script_dead_letters.discard.
    """,
    permission: "scripts:deploy",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/scripts/dead_letters"},
    risk: :read,
    toolset: :scripts,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{
          dead_letters: [
            %{
              id: 42,
              hook: "crash.report",
              worker: "Ket.Scripts.Jobs.Hook",
              attempts: 5,
              max_attempts: 5,
              errors: ["script timed out"],
              inserted_at: "2026-03-01T10:00:00.000000Z",
              discarded_at: "2026-03-01T10:05:00.000000Z"
            }
          ],
          next: nil
        },
        note: "newest dead letters"
      }
    ]

  @impl true
  def run(_actor, input, opts),
    do:
      DeadLetters.list(opts[:target].env_id,
        before: input.before,
        limit: input.limit || 50
      )
end

defmodule Ket.Ops.ScriptDeadLetters.Retry do
  @moduledoc "Op `script_dead_letters.retry` (03 §10.2)."
  alias Ket.Ops.ScriptHandlers.Schemas
  alias Ket.Scripts.DeadLetters
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.env_input(
        "ScriptDeadLettersRetryInput",
        %{id: %Schema{type: :integer, description: "the dead letter's job id"}},
        [:id]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(Schemas.object("ScriptDeadLettersRetryOutput", "{id, state}"))
  end

  use Ket.Op,
    name: "script_dead_letters.retry",
    summary: "Retry a script dead letter",
    description: """
    Puts a discarded script job of the environment back in the queue with its attempts reset. It runs the same hook
    with the same payload and idempotency key, so bridge writes of attempts that already succeeded are not
    repeated. Unknown ids and other environments' jobs are not_found.
    """,
    permission: "scripts:deploy",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/scripts/dead_letters/:id/retry"},
    risk: :write,
    toolset: :scripts,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: 42},
        output: %{id: 42, state: "available"},
        note: "run it again"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, r} <- DeadLetters.retry(opts[:target].env_id, input.id),
         do: {:ok, r, %{id: [nil, input.id]}}
  end
end

defmodule Ket.Ops.ScriptDeadLetters.Discard do
  @moduledoc "Op `script_dead_letters.discard` (03 §10.2)."
  alias Ket.Ops.ScriptHandlers.Schemas
  alias Ket.Scripts.DeadLetters
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.env_input(
        "ScriptDeadLettersDiscardInput",
        %{id: %Schema{type: :integer, description: "the dead letter's job id"}},
        [:id]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(Schemas.object("ScriptDeadLettersDiscardOutput", "{id, state}"))
  end

  use Ket.Op,
    name: "script_dead_letters.discard",
    summary: "Delete a script dead letter",
    description: """
    Deletes a discarded script job of the environment for good, with its payload. It cannot be retried afterwards.
    """,
    permission: "scripts:deploy",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:delete, "/api/v1/environments/:env_id/scripts/dead_letters/:id"},
    risk: :destructive,
    confirm: :destructive,
    undo: :irreversible,
    toolset: :scripts,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: 42},
        output: %{id: 42, state: "cancelled"},
        note: "drop it"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, r} <- DeadLetters.discard(opts[:target].env_id, input.id),
         do: {:ok, r, %{id: [input.id, nil]}}
  end
end
