defmodule Ket.Ops.Issues.Tags do
  @moduledoc "Op `issues.tags` (added #103, 06 §2.13): the tag and device value distribution of a crash issue."

  alias Ket.Crashes.{Issues, Occurrences}
  alias Ket.Ops.Insights.Query
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IssuesTagsInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        id: %Schema{type: :string, description: "`iss_` id"},
        days: %Schema{type: :integer, minimum: 1, maximum: 90, description: "window, default 30"}
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IssuesTagsOutput",
      type: :object,
      properties: %{
        days: %Schema{type: :integer},
        total: %Schema{type: :integer, description: "occurrences in the window"},
        tags: %Schema{
          type: :array,
          description: "keys sorted; each with its 10 most frequent values",
          items: %Schema{
            type: :object,
            properties: %{
              key: %Schema{type: :string},
              values: %Schema{
                type: :array,
                items: %Schema{
                  type: :object,
                  properties: %{
                    value: %Schema{type: :string},
                    count: %Schema{type: :integer}
                  }
                }
              }
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "issues.tags",
    summary: "Tag distribution of a crash issue",
    description: """
    The value distribution of one crash issue's occurrences (with the issues merged into it) over the last days
    (default 30, at most 90): release, os, device_model, app_version, platform and country_code plus every tag the
    SDK sent, each key with its 10 most frequent values and their occurrence counts; total is the occurrence count
    of the window, so count / total is a value's share. Empty values are left out.
    """,
    permission: "issues:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/issues/:id/tags"},
    risk: :read,
    toolset: :crashes,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "iss_01h455vb4pex5vsknk084sn02q"},
        output: %{
          days: 30,
          total: 42,
          tags: [
            %{
              key: "browser",
              values: [%{value: "Chrome", count: 30}, %{value: "Firefox", count: 12}]
            },
            %{key: "release", values: [%{value: "web@1.4.3", count: 42}]}
          ]
        },
        note: "an issue seen in one release, mostly on Chrome"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    env_id = opts[:target].env_id
    days = input.days || 30
    ch = [database: Query.database(), days: days] ++ Keyword.take(opts, [:conn])

    with {:ok, ids} <- Issues.with_merged(env_id, input.id),
         {:ok, out} <- Occurrences.issue_tags(env_id, ids, ch) do
      {:ok, Map.put(out, :days, days)}
    end
  end
end
