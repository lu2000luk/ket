defmodule Ket.Ops.Issues.IssueView do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Crashes.Issues
  alias OpenApiSpex.Schema

  @dt %Schema{type: :string, format: :"date-time"}
  @dtn %Schema{type: :string, format: :"date-time", nullable: true}
  @sn %Schema{type: :string, nullable: true}

  @fields %{
    id: %Schema{type: :string, description: "`iss_` id (deterministic from the fingerprint)"},
    short_id: %Schema{type: :string, description: "<PROJECT_SLUG>-<n>"},
    env_id: %Schema{type: :string},
    title: %Schema{type: :string},
    culprit: @sn,
    platform: %Schema{type: :string},
    level: %Schema{type: :string, enum: ~w(debug info warning error fatal)},
    status: %Schema{type: :string, enum: ~w(unresolved resolved ignored)},
    substatus: %Schema{type: :string, enum: ~w(new ongoing regressed escalating)},
    resolution: %Schema{
      type: :object,
      nullable: true,
      additionalProperties: true,
      description: "{mode: now|in_release|in_next_release, release?}"
    },
    ignore_condition: %Schema{
      type: :object,
      nullable: true,
      additionalProperties: true,
      description:
        "{mode: forever|until_count|until_date|until_users, count?, until?, window_s?, since}"
    },
    priority: %Schema{type: :integer, description: "effective priority 1..5 (5 = most urgent)"},
    priority_auto: %Schema{
      type: :integer,
      description: "max occurrence priority over the last 24 h"
    },
    priority_override: %Schema{type: :integer, nullable: true},
    assignee_id: @sn,
    first_seen_at: @dt,
    last_seen_at: @dt,
    times_seen: %Schema{type: :integer, description: "approximate; stats are exact"},
    first_release: @sn,
    last_release: @sn,
    resolved_at: @dtn,
    regressed_at: @dtn,
    merged_into_id: @sn,
    links: %Schema{
      type: :array,
      items: %Schema{type: :object, additionalProperties: true},
      description: "external tracker links {url, provider, title, added_at}"
    },
    fingerprint: %Schema{type: :string, description: "32 hex chars"},
    grouping_version: %Schema{type: :integer},
    overflow: %Schema{type: :boolean, description: "the catch-all issue of a new-issue storm"}
  }

  @doc false
  def fields, do: @fields

  OpenApiSpex.schema(%{title: "CrashIssue", type: :object, properties: @fields})

  @doc false
  def render(issue, target), do: Issues.view(issue, slug(target))

  @doc false
  def slug(target) do
    case Ket.Tenancy.get_project(target.project_id) do
      nil -> "issue"
      p -> p.slug
    end
  end

  @doc false
  def example,
    do: %{
      id: "iss_01h455vb4pex5vsknk084sn02q",
      short_id: "APP-12",
      env_id: "env_01h455vb4pex5vsknk084sn02q",
      title: "TypeError: x is undefined",
      culprit: "applyCoupon (src/cart/coupon.ts)",
      platform: "javascript",
      level: "error",
      status: "unresolved",
      substatus: "new",
      resolution: nil,
      ignore_condition: nil,
      priority: 3,
      priority_auto: 3,
      priority_override: nil,
      assignee_id: nil,
      first_seen_at: "2026-11-20T10:00:00.123Z",
      last_seen_at: "2026-11-21T09:12:00.000Z",
      times_seen: 42,
      first_release: "web@1.4.2",
      last_release: "web@1.4.3",
      resolved_at: nil,
      regressed_at: nil,
      merged_into_id: nil,
      links: [],
      fingerprint: "4f9a1c2b3d4e5f60718293a4b5c6d7e8",
      grouping_version: 1,
      overflow: false
    }
end

defmodule Ket.Ops.Issues.IssueDetail do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Issues.IssueView
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "CrashIssueDetail",
    type: :object,
    properties:
      Map.merge(IssueView.fields(), %{
        merged_ids: %Schema{type: :array, items: %Schema{type: :string}},
        suspect_commits: %Schema{
          type: :object,
          nullable: true,
          description:
            "commits of the release the issue appeared (or regressed) in that touched its in-app stack files " <>
              "(the project's release source; null without stack paths): release, paths and up to 3 commits " <>
              "(sha, author_name, author_email, message, url, files, score = matched frames)",
          additionalProperties: true
        },
        stats: %Schema{
          type: :object,
          nullable: true,
          description: "exact ClickHouse counts (null when ClickHouse is unavailable)",
          properties: %{
            occurrences: %Schema{type: :integer},
            users: %Schema{type: :integer},
            occurrences_24h: %Schema{type: :integer},
            users_24h: %Schema{type: :integer},
            latest_id: %Schema{type: :string, nullable: true, description: "newest occurrence id"},
            hourly: %Schema{
              type: :array,
              items: %Schema{
                type: :object,
                properties: %{
                  hour: %Schema{type: :string, format: :"date-time"},
                  occurrences: %Schema{type: :integer}
                }
              }
            }
          }
        }
      })
  })
end

defmodule Ket.Ops.Issues.Activity do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "CrashIssueActivity",
    type: :object,
    properties: %{
      id: %Schema{type: :string},
      issue_id: %Schema{type: :string},
      kind: %Schema{
        type: :string,
        description: "comment, status, assign, priority, merge, regression or link"
      },
      actor_kind: %Schema{type: :string},
      actor_id: %Schema{type: :string, nullable: true},
      data: %Schema{type: :object, additionalProperties: true},
      inserted_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @doc false
  def example,
    do: %{
      id: "0193f1c2-5a2b-7c3d-8e4f-123456789abc",
      issue_id: "iss_01h455vb4pex5vsknk084sn02q",
      kind: "comment",
      actor_kind: "member",
      actor_id: "mem_01h455vb4pex5vsknk084sn02q",
      data: %{"text" => "Fixed by #482"},
      inserted_at: "2026-11-21T09:12:00.000Z"
    }
end

defmodule Ket.Ops.Issues.Changes do
  @moduledoc false
  # the workflow fields `issues.update` and `issues.bulk_update` share
  alias OpenApiSpex.Schema

  @doc false
  def fields,
    do: %{
      status: %Schema{type: :string, enum: ~w(unresolved resolved ignored)},
      resolution: %Schema{
        type: :object,
        properties: %{
          mode: %Schema{type: :string, enum: ~w(now in_release in_next_release)},
          release: %Schema{type: :string, maxLength: 200, description: "for in_release"}
        },
        additionalProperties: false
      },
      ignore: %Schema{
        type: :object,
        properties: %{
          mode: %Schema{type: :string, enum: ~w(forever until_count until_date until_users)},
          count: %Schema{type: :integer, minimum: 1},
          until: %Schema{type: :string, format: :"date-time"},
          window_s: %Schema{type: :integer, minimum: 60, maximum: 2_592_000}
        },
        additionalProperties: false
      },
      assignee: %Schema{
        type: :string,
        nullable: true,
        description: "member id or email of the org; null unassigns"
      },
      priority_override: %Schema{
        type: :integer,
        minimum: 1,
        maximum: 5,
        nullable: true,
        description: "null clears"
      }
    }

  @doc "The workflow params of a cast input, explicit nulls (`opts[:nulls]`) kept."
  def params(input, opts) do
    p =
      input
      |> Ket.Op.params()
      |> Map.take([:status, :resolution, :ignore, :assignee, :priority_override])

    p = Map.merge(p, Ket.Op.nulls(opts, [:assignee, :priority_override]))
    Map.new(p, fn {k, v} -> {k, plain(v)} end)
  end

  # nested schema structs to plain maps
  defp plain(%DateTime{} = v), do: v

  defp plain(%_{} = s),
    do: s |> Map.from_struct() |> Map.reject(fn {_, v} -> is_nil(v) end) |> plain()

  defp plain(%{} = m), do: Map.new(m, fn {k, v} -> {k, plain(v)} end)
  defp plain(v), do: v
end
