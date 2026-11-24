defmodule Ket.Ops.GroupingRules.Get do
  @moduledoc "Op `grouping_rules.get` (06 §2.6): an environment's fingerprint and stack-trace rules."

  alias Ket.Crashes.Grouping.Rules
  alias Ket.Ops.GroupingRules.RulesView
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "GroupingRulesGetInput",
      type: :object,
      properties: %{env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}},
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "grouping_rules.get",
    summary: "Read crash grouping rules",
    description: """
    Reads the environment's server-side crash grouping rules: fingerprint_rules (match on exception type, value
    regex, frame path or function glob, or a tag; the first match sets the fingerprint, {{ default }} keeps the
    default grouping as a component) and stack_rules (+app, -app or -group per frame by path, function or package
    glob). Change them with grouping_rules.update.
    """,
    permission: "issues:read",
    scope: :environment,
    input: Input,
    output: RulesView,
    http: {:get, "/api/v1/environments/:env_id/grouping-rules"},
    risk: :read,
    toolset: :crashes,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: RulesView.example([:fingerprint_rules, :stack_rules]),
        note: "the rules"
      }
    ]

  @impl true
  def run(_actor, _input, opts) do
    target = opts[:target]
    stored = Rules.stored(target.env.settings)
    {:ok, RulesView.view(target.env_id, stored, [:fingerprint_rules, :stack_rules])}
  end
end
