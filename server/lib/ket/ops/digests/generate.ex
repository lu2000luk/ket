defmodule Ket.Ops.Digests.Generate do
  @moduledoc "Op `digests.generate` (07 §8.3, prompt `weekly_review`): build a digest now."

  alias Ket.Agent.Digests
  alias Ket.Ops.Digests.{Item, Reach}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DigestsGenerateInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        period_end: %Schema{
          type: :string,
          format: :"date-time",
          description: "end of the 7-day period (default: now, to the hour)"
        },
        deliver: %Schema{
          type: :boolean,
          description: "also send it to the digest channels (default false)"
        }
      },
      required: [:project_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "digests.generate",
    summary: "Build a weekly digest now",
    description: """
    Builds the project's digest for the 7 days ending at period_end (default now) and stores it (a rerun for the
    same period replaces it): the fact sheet from ClickHouse and the app DB, a narrative of at most 250 words from
    the ket.agent.fast model whose every number must match the fact sheet (one retry, then the fact template).
    With deliver it is also sent to the digest channels. The weekly digest runs by itself on Mondays 08:00
    project time.
    """,
    permission: "insights:write",
    scope: :project,
    input: Input,
    output: Item,
    http: {:post, "/api/v1/projects/:project_id/digests"},
    # deliver: true sends the fact sheet to the channels
    risk: :egress,
    toolset: :insights,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q"},
        output: Item.example(),
        note: "an on-demand weekly review"
      }
    ]

  # ClickHouse, model and channel calls run outside the write transaction
  @impl true
  def prepare(actor, input, opts),
    do: {:ok, Keyword.put(opts, :digest, generate(actor, input, opts))}

  @impl true
  def run(actor, input, opts) do
    with {:ok, d} <- opts[:digest] || generate(actor, input, opts), do: {:ok, Digests.view(d)}
  end

  defp generate(actor, input, opts) do
    project = Ket.Tenancy.get_project(opts[:target].project_id)

    with :ok <- Reach.check(actor, "insights:write", opts[:target]) do
      Digests.generate(
        project,
        Keyword.take(opts, [:conn, :database]) ++
          [period_end: input.period_end, deliver: input.deliver == true]
      )
    end
  end
end
