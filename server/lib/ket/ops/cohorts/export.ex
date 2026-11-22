defmodule Ket.Ops.Cohorts.Export do
  @moduledoc "Op `cohorts.export` (02 §10.6 consumers: exports): members with user properties, JSON or CSV pages."

  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CohortsExportInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        id: %Schema{type: :string, description: "`coh_` id"},
        properties: %Schema{
          type: :array,
          items: %Schema{type: :string, minLength: 1, maxLength: 200},
          maxItems: 20,
          description: "user property keys to include"
        },
        format: %Schema{type: :string, enum: ["json", "csv"], default: "json"},
        limit: %Schema{type: :integer, minimum: 1, maximum: 10_000, default: 1000},
        after: %Schema{type: :string, description: "`next` of the previous page"}
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CohortsExportOutput",
      type: :object,
      properties: %{
        members: %Schema{
          type: :array,
          items: %Schema{type: :object},
          description: "[{user_id, properties: {key: value | null}}]"
        },
        csv: %Schema{type: :string, description: "format csv: the page as CSV (user_id,<keys>)"},
        next: %Schema{type: :string, nullable: true}
      }
    })
  end

  use Ket.Op,
    name: "cohorts.export",
    summary: "Export a cohort's members with properties",
    description: """
    Returns one page of the cohort's members in this environment (canonical usr_ ids in id order, up to 10000) with
    the latest value of up to 20 user properties each; `format: "csv"` adds the page as CSV text with a header row.
    Pass `next` as `after` for the following page (null at the end). Unset properties are null. Without pii:read,
    values of PII-tagged properties are "[pii]". Each call is audited (read:cohorts.export).
    """,
    permission: "cohorts:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/cohorts/:id/export"},
    risk: :read,
    toolset: :cohorts,
    pii_output: true,
    audit_read: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "coh_01h455vb4pex5vsknk084sn02q",
          properties: ["email", "plan"],
          format: "csv"
        },
        output: %{
          members: [
            %{
              user_id: "usr_01h455vb4pex5vsknk084sn02q",
              properties: %{"email" => "ada@example.com", "plan" => "pro"}
            }
          ],
          next: nil,
          csv: "user_id,email,plan
usr_01h455vb4pex5vsknk084sn02q,ada@example.com,pro
"
        },
        note: "CSV with email and plan"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    t = opts[:target]

    with {:ok, c} <- Ket.Cohorts.get(t.project_id, input.id) do
      Ket.Cohorts.export(t.env_id, c,
        properties: input.properties || [],
        format: input.format || "json",
        limit: input.limit || 1000,
        after: input.after,
        mask: opts[:mask_pii],
        conn: opts[:conn]
      )
    end
  end
end
