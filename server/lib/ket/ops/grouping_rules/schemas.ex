defmodule Ket.Ops.GroupingRules.RulesView do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  @rule %Schema{type: :object, additionalProperties: true}

  @doc false
  def rule, do: @rule

  OpenApiSpex.schema(%{
    title: "CrashGroupingRules",
    type: :object,
    properties: %{
      env_id: %Schema{type: :string},
      fingerprint_rules: %Schema{type: :array, items: @rule},
      stack_rules: %Schema{type: :array, items: @rule},
      ownership_rules: %Schema{type: :array, items: @rule},
      preview: %Schema{
        type: :object,
        nullable: true,
        description:
          "dry_run: issues of the last 24 h whose next occurrence would group elsewhere",
        properties: %{
          sampled: %Schema{
            type: :integer,
            description: "issues seen in the last 24 h (at most 1000)"
          },
          would_regroup: %Schema{type: :integer},
          new_groups: %Schema{type: :integer, description: "distinct issues they would go to"}
        }
      }
    }
  })

  @doc "The view of an environment's stored rules."
  def view(env_id, stored, keys),
    do: Map.merge(%{env_id: env_id}, Map.new(keys, &{&1, stored[Atom.to_string(&1)]}))

  @doc false
  def example(keys),
    do:
      Map.take(
        %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          fingerprint_rules: [
            %{
              "match" => %{"type" => "ChunkLoadError"},
              "fingerprint" => ["chunk-load-failure"]
            }
          ],
          stack_rules: [%{"match" => %{"path_glob" => "**/vendor/**"}, "action" => "-app"}],
          ownership_rules: [
            %{
              "match" => %{"path_glob" => "src/cart/**"},
              "assignee" => "mem_01h455vb4pex5vsknk084sn02q"
            }
          ]
        },
        [:env_id | keys]
      )
end
