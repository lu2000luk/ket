defmodule Ket.Ops.PiiFindings.List do
  @moduledoc "Op `pii_findings.list` (06 §5.4.2, §7): the PII review queue."

  alias Ket.Compliance.PII.Findings
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "PiiFindingsListInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          context: %Schema{
            type: :string,
            enum: ["event_props", "crash", "breadcrumbs", "feedback", "ai_outbound"]
          },
          detector: %Schema{type: :string, description: "a built-in or custom detector name"},
          class: %Schema{type: :string, enum: ["secret", "contact", "identifier"]}
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "PiiFindingsPage",
      type: :object,
      properties: %{
        findings: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              id: %Schema{type: :string},
              context: %Schema{type: :string},
              detector: %Schema{type: :string},
              class: %Schema{type: :string},
              action: %Schema{
                type: :string,
                description: "what ingest did: redact, hash, drop_property, ..."
              },
              path: %Schema{type: :string, description: "JSON pointer of the value in the item"},
              ref: %Schema{
                type: :string,
                nullable: true,
                description: "the event uuid or crash event id"
              },
              inserted_at: %Schema{type: :string, format: :"date-time"}
            }
          }
        },
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "pii_findings.list",
    summary: "List sampled PII findings (the PII review queue)",
    description: """
    Lists a sample of the PII the ingest scrubber found in an environment, newest first: the context (event_props,
    crash, breadcrumbs, ...), the detector and class, the action taken (redact, hash, drop_property, drop_event,
    flag_only), the JSON-pointer path of the value and the item's id (event uuid or crash event id). Values are never
    stored. At most one sample per context and detector per minute and node; kept 30 days. Use it to tune pii_rules
    (e.g. tag a property or add a custom detector).
    """,
    permission: "compliance:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/pii-findings"},
    risk: :read,
    toolset: :compliance,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", context: "crash"},
        output: %{
          findings: [
            %{
              id: "pif_01h455vb4pex5vsknk084sn02q",
              context: "crash",
              detector: "email",
              class: "contact",
              action: "redact",
              path: "/exception/0/value",
              ref: "0193f1c2-5a2b-7c3d-8e4f-123456789abc",
              inserted_at: "2026-11-22T10:00:00.000000Z"
            }
          ],
          next: nil
        },
        note: "emails found in crash messages"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    filters = Map.take(Ket.Op.params(input), [:context, :detector, :class])

    with {:ok, {rows, next}} <- Findings.list(opts[:target].env_id, filters, Page.opts(input)) do
      {:ok, %{findings: Enum.map(rows, &view/1), next: next}}
    end
  end

  defp view(f),
    do: Map.take(f, [:id, :context, :detector, :class, :action, :path, :ref, :inserted_at])
end
