defmodule Ket.Ops.GroupingRules.Update do
  @moduledoc "Op `grouping_rules.update` (06 §2.6, §2.13): replace fingerprint and stack-trace rules."

  alias Ket.Crashes.{Grouping, Occurrences}
  alias Ket.Crashes.Grouping.Rules
  alias Ket.Ops.GroupingRules.RulesView
  alias Ket.Ops.Insights.Query
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "GroupingRulesUpdateInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        fingerprint_rules: %Schema{
          type: :array,
          maxItems: 100,
          items: RulesView.rule(),
          description:
            ~s([{match: {type?, value_regex?, path_glob?, function_glob?, tag?: "k=v"}, fingerprint: ["...", "{{ default }}"]}])
        },
        stack_rules: %Schema{
          type: :array,
          maxItems: 100,
          items: RulesView.rule(),
          description:
            "[{match: {path_glob?, function_glob?, package?}, action: +app | -app | -group}]"
        },
        dry_run: %Schema{
          type: :boolean,
          description: "true: validate and preview the regrouping, store nothing"
        }
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "grouping_rules.update",
    summary: "Change crash grouping rules",
    description: """
    Replaces the environment's fingerprint_rules and/or stack_rules (an omitted list is kept; at most 100 each).
    Globs: ** any characters, * and ? within a path segment. Rules apply to new occurrences only, history is not
    regrouped, and a changed fingerprint opens new issues. dry_run: true validates and returns preview: how many of
    the issues seen in the last 24 h would get their next occurrence grouped elsewhere, without storing.
    """,
    permission: "issues:admin",
    scope: :environment,
    input: Input,
    output: RulesView,
    http: {:put, "/api/v1/environments/:env_id/grouping-rules"},
    risk: :write,
    confirm: :production,
    dry_run: true,
    toolset: :crashes,
    idempotent: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          fingerprint_rules: [
            %{match: %{type: "ChunkLoadError"}, fingerprint: ["chunk-load-failure"]}
          ],
          dry_run: true
        },
        output:
          Map.put(RulesView.example([:fingerprint_rules, :stack_rules]), :preview, %{
            sampled: 120,
            would_regroup: 4,
            new_groups: 1
          }),
        note: "preview grouping all chunk load errors together"
      }
    ]

  @keys [:fingerprint_rules, :stack_rules]
  @kinds %{fingerprint_rules: :fingerprint, stack_rules: :stack}

  @impl true
  def run(_actor, input, opts) do
    target = opts[:target]

    with {:ok, lists} <- validate(input) do
      if input.dry_run do
        preview(target, lists, opts)
      else
        store(target, lists)
      end
    end
  end

  defp validate(input) do
    Enum.reduce_while(@keys, {:ok, %{}}, fn k, {:ok, acc} ->
      case validate_list(k, Map.get(input, k)) do
        :skip -> {:cont, {:ok, acc}}
        {:ok, rules} -> {:cont, {:ok, Map.put(acc, Atom.to_string(k), rules)}}
        error -> {:halt, error}
      end
    end)
  end

  defp validate_list(_k, nil), do: :skip
  defp validate_list(k, list), do: Rules.validate(@kinds[k], list)

  defp store(target, lists) do
    # re-read under lock: `settings` is rewritten whole
    env = Ket.Tenancy.lock_environment(target.env)
    old = Rules.stored(env.settings)

    with {:ok, env} <-
           Ket.Tenancy.update_environment(env, %{settings: Rules.put(env.settings, lists)}) do
      Rules.changed(env.id)
      new = Rules.stored(env.settings)
      changes = Map.new(lists, fn {k, v} -> {k, [old[k], v]} end)
      {:ok, Map.put(RulesView.view(env.id, new, @keys), :preview, nil), changes}
    end
  end

  defp preview(target, lists, opts) do
    stored = Map.merge(Rules.stored(target.env.settings), lists)
    rules = Rules.compile(stored)
    merges = Rules.get(target.env_id).merges
    since = DateTime.add(DateTime.utc_now(), -86_400, :second)
    ch = [database: Query.database()] ++ Keyword.take(opts, [:conn])

    with {:ok, latest} <- Occurrences.latest_payloads(target.env_id, since, ch) do
      moved =
        for {issue_id, event} <- latest,
            g = Grouping.group(Map.drop(event, ["grouping", "issue_id"]), rules),
            hex = Base.encode16(g.fingerprint, case: :lower),
            new_id = Map.get(merges, hex) || Ket.ID.derive_issue(target.env_id, g.fingerprint),
            new_id != issue_id,
            do: new_id

      preview = %{
        sampled: length(latest),
        would_regroup: length(moved),
        new_groups: moved |> Enum.uniq() |> length()
      }

      {:ok, Map.put(RulesView.view(target.env_id, stored, @keys), :preview, preview), :unchanged}
    end
  end
end
