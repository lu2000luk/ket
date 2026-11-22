defmodule Ket.Ops.Crashes.Context do
  @moduledoc "Op `crashes.context` (06 §2.8): breadcrumbs, events before the crash, flags at crash time, AI links."

  alias Ket.Crashes.Context, as: CrashContext
  alias Ket.Ops.Insights.Query
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CrashesContextInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        id: %Schema{type: :string, description: "the event id (UUID)"}
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    @flag %Schema{
      type: :object,
      properties: %{
        key: %Schema{type: :string},
        variant: %Schema{type: :string, nullable: true, description: "the variant at crash time"},
        source: %Schema{type: :string, enum: ["sdk", "exposure", "sdk+exposure"]},
        exposed_variant: %Schema{type: :string, nullable: true},
        exposed_at: %Schema{type: :string, format: :"date-time", nullable: true},
        flag_id: %Schema{
          type: :string,
          nullable: true,
          description: "`flg_` id; null for an unknown key"
        },
        name: %Schema{type: :string, nullable: true},
        version: %Schema{
          type: :integer,
          nullable: true,
          description: "the flag's environment version in force at crash time"
        },
        current_version: %Schema{type: :integer, nullable: true}
      }
    }

    @event %Schema{
      type: :object,
      properties: %{
        uuid: %Schema{type: :string},
        event: %Schema{type: :string},
        ts: %Schema{type: :string, format: :"date-time"},
        pathname: %Schema{type: :string}
      }
    }

    OpenApiSpex.schema(%{
      title: "CrashContext",
      type: :object,
      properties: %{
        id: %Schema{type: :string, description: "the event id (UUID)"},
        ts: %Schema{type: :string, format: :"date-time"},
        breadcrumbs: %Schema{
          type: :array,
          description: "oldest first: ts (epoch ms), type, category, level, message, data",
          items: %Schema{type: :object, additionalProperties: true}
        },
        events_before: %Schema{type: :array, items: @event},
        flags: %Schema{type: :array, items: @flag},
        ai: %Schema{
          type: :object,
          properties: %{
            conversation_id: %Schema{type: :string, nullable: true},
            message_id: %Schema{type: :string, nullable: true},
            preceding_request: %Schema{
              type: :object,
              nullable: true,
              properties: %{
                id: %Schema{type: :string, description: "`air_` id"},
                conversation_id: %Schema{type: :string, nullable: true},
                ts: %Schema{type: :string, format: :"date-time"}
              }
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "crashes.context",
    summary: "Read what happened around a crash",
    description: """
    Returns the context of one crash occurrence for triage: `breadcrumbs` (the SDK's last 100 navigation, http,
    click, console, log and event entries, oldest first), `events_before` (the session's analytics events in the
    5 minutes before the crash, newest first, at most 200; the user's when there is no session), `flags` (the
    flags at crash time: the SDK's $active_flags and the user's flag exposures that day, each with its variant,
    flag id and the flag version in force at the crash) and `ai` (the linked AI conversation and the AI request
    just before the crash).
    """,
    permission: "crashes:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/crashes/:id/context"},
    risk: :read,
    pii_output: true,
    toolset: :crashes,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "0193f1c2-5a2b-7c3d-8e4f-123456789abc"
        },
        output: %{
          id: "0193f1c2-5a2b-7c3d-8e4f-123456789abc",
          ts: "2026-11-20T10:00:00.123Z",
          breadcrumbs: [
            %{
              "ts" => 1_763_632_799_000,
              "type" => "http",
              "category" => "fetch",
              "level" => "info",
              "message" => "GET /api/cart 500",
              "data" => %{"status" => 500}
            }
          ],
          events_before: [
            %{
              uuid: "0193f1c2-5a2b-7c3d-8e4f-000000000001",
              event: "checkout_started",
              ts: "2026-11-20T09:59:58.000Z",
              pathname: "/checkout"
            }
          ],
          flags: [
            %{
              key: "new-checkout",
              variant: "treatment",
              source: "sdk+exposure",
              exposed_variant: "treatment",
              exposed_at: "2026-11-20T09:58:00.000Z",
              flag_id: "flg_01h455vb4pex5vsknk084sn02q",
              name: "New checkout",
              version: 7,
              current_version: 8
            }
          ],
          ai: %{conversation_id: nil, message_id: nil, preceding_request: nil}
        },
        note: "a crash after a failed request with one flag in play"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]

    CrashContext.get(
      target.env_id,
      input.id,
      Keyword.take(opts, [:conn]) ++
        [database: Query.database(), mask_pii: not Ket.Authz.can?(actor, "pii:read", target)]
    )
  end
end
