defmodule Ket.Ops.GroupingRules.OwnershipGet do
  @moduledoc "Op `ownership_rules.get` (06 §2.7.1): the rules that auto-assign new crash issues."

  alias Ket.Crashes.Grouping.Rules
  alias Ket.Ops.GroupingRules.RulesView
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "OwnershipRulesGetInput",
      type: :object,
      properties: %{env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}},
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ownership_rules.get",
    summary: "Read crash ownership rules",
    description: """
    Reads the environment's ownership rules: [{match: {path_glob?, url_glob?, tag?: "k=v", type?}, assignee:
    mem_...}]. The first rule matching a new issue's first occurrence (any in-app or other frame path, the request
    URL, a tag, the exception type) assigns the issue to that member.
    """,
    permission: "issues:read",
    scope: :environment,
    input: Input,
    output: RulesView,
    http: {:get, "/api/v1/environments/:env_id/ownership-rules"},
    risk: :read,
    toolset: :crashes,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: RulesView.example([:ownership_rules]),
        note: "the ownership rules"
      }
    ]

  @impl true
  def run(_actor, _input, opts) do
    target = opts[:target]
    {:ok, RulesView.view(target.env_id, Rules.stored(target.env.settings), [:ownership_rules])}
  end
end

defmodule Ket.Ops.GroupingRules.OwnershipUpdate do
  @moduledoc "Op `ownership_rules.update` (06 §2.7.1): replace the rules that auto-assign new crash issues."

  alias Ket.Crashes.Grouping.Rules
  alias Ket.Ops.GroupingRules.RulesView
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "OwnershipRulesUpdateInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        ownership_rules: %Schema{
          type: :array,
          maxItems: 100,
          items: RulesView.rule(),
          description:
            ~s([{match: {path_glob?, url_glob?, tag?: "k=v", type?}, assignee: "mem_..."}])
        }
      },
      required: [:env_id, :ownership_rules],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ownership_rules.update",
    summary: "Change crash ownership rules",
    description: """
    Replaces the environment's ownership rules (at most 100): the first rule whose match (path_glob over frame
    paths, url_glob over the request URL, tag k=v, exception type) fits a new issue's first occurrence assigns it
    to the rule's member (an enabled member with a role in this organization or project). Existing issues keep their assignee.
    """,
    permission: "issues:admin",
    scope: :environment,
    input: Input,
    output: RulesView,
    http: {:put, "/api/v1/environments/:env_id/ownership-rules"},
    risk: :write,
    toolset: :crashes,
    idempotent: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          ownership_rules: [
            %{match: %{path_glob: "src/cart/**"}, assignee: "mem_01h455vb4pex5vsknk084sn02q"}
          ]
        },
        output: RulesView.example([:ownership_rules]),
        note: "cart crashes go to one member"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    target = opts[:target]

    with {:ok, rules} <- Rules.validate(:ownership, input.ownership_rules),
         :ok <- members(rules, target) do
      env = Ket.Tenancy.lock_environment(target.env)
      old = Rules.stored(env.settings)["ownership_rules"]
      settings = Rules.put(env.settings, %{"ownership_rules" => rules})

      with {:ok, env} <- Ket.Tenancy.update_environment(env, %{settings: settings}) do
        Rules.changed(env.id)
        view = RulesView.view(env.id, Rules.stored(env.settings), [:ownership_rules])
        {:ok, view, %{ownership_rules: [old, rules]}}
      end
    end
  end

  defp members(rules, target) do
    bad = for %{"assignee" => a} <- rules, not member_of?(a, target), uniq: true, do: a

    if bad == [],
      do: :ok,
      else:
        {:error,
         Ket.Error.new(
           :invalid_input,
           "not enabled members of this organization: #{Enum.join(bad, ", ")}"
         )}
  end

  defp member_of?(id, target) do
    case Ket.Tenancy.enabled_member(id) do
      nil -> false
      m -> Ket.Tenancy.member_roles(m.id, target.org_id, target.project_id) != []
    end
  end
end
