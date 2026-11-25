defmodule Ket.Ops.Findings.List do
  @moduledoc "Op `findings.list` (07 §8.2): the findings inbox of an environment."

  alias Ket.Agent.Findings
  alias Ket.Ops.Findings.Item
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FindingsListInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          status: %Schema{type: :string, enum: ~w(open acknowledged dismissed resolved)},
          family: %Schema{
            type: :string,
            enum: ~w(event_volume dau crash new_issues ai_cost ai_errors script_errors srm)
          },
          severity: %Schema{type: :string, enum: ~w(info warning critical)}
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FindingsPage",
      type: :object,
      properties: %{findings: %Schema{type: :array, items: Item}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "findings.list",
    summary: "List anomaly findings",
    description: """
    Lists the findings inbox of an environment, newest first: anomalies the hourly scan detected on event volume
    (top 50 events), daily active users, crash occurrences per issue, new crash issues, AI spend and AI errors per
    model alias, script errors per deployment, and experiment sample-ratio mismatches. Each has the observed value,
    the baseline (median of the same hour-of-week over 6 weeks), a robust z score, severity, facts with the top 3
    contributors (country, os, client, app version or release) and a generated summary. Filter by status, family
    or severity. Findings are sent nowhere unless the project enabled notifications (findings.settings_update).
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/findings"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", status: "open"},
        output: %{findings: [Item.example()], next: nil},
        note: "open findings"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    filters = Map.take(Ket.Op.params(input), [:status, :family, :severity])

    with {:ok, {rows, next}} <- Findings.list(opts[:target].env_id, filters, Page.opts(input)) do
      {:ok, %{findings: Enum.map(rows, &Findings.view/1), next: next}}
    end
  end
end
