defmodule Ket.Query.Ast do
  @moduledoc """
  The insight AST shared by the dashboard, REST, MCP and the agent (02 §10.2), as OpenApiSpex schemas.

  `cast/1` turns a string-keyed map (decoded JSON) into `%Ket.Query.Ast{}`, then `Ket.Query.Validate` checks
  the semantics the schema cannot (math/property pairing, limits, formulas). The schema lists only the kinds
  that exist: stage 2 (funnel, retention) adds its kinds to `Ket.Query.Vocab.kinds/0` and its own fields to the struct.
  """
  require OpenApiSpex
  alias Ket.Query.Vocab
  alias OpenApiSpex.Schema

  defmodule DateRange do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Query.Vocab
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "InsightDateRange",
      type: :object,
      description:
        "`from`/`to`: relative `-30d` (units m h d w M y; `to` = end of that unit), a date `2026-03-01` " <>
          "(local midnight; as `to` it includes the whole day), a local datetime `2026-03-01T10:00:00` or an " <>
          "ISO 8601 instant with offset. `to: null` = now. `timezone` is an IANA name, default the project's.",
      properties: %{
        from: %Schema{type: :string, maxLength: 64},
        to: %Schema{type: :string, maxLength: 64, nullable: true},
        timezone: %Schema{type: :string, maxLength: 64, nullable: true}
      },
      required: [:from],
      additionalProperties: false
    })
  end

  defmodule Filter do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Query.Vocab
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "InsightFilter",
      type: :object,
      properties: %{
        scope: %Schema{type: :string, enum: Vocab.scopes()},
        prop: %Schema{type: :string, maxLength: 200, nullable: true},
        op: %Schema{type: :string, enum: Vocab.ops()},
        group_type: %Schema{
          type: :string,
          maxLength: 64,
          nullable: true,
          description: "scope group: the group type name; `prop` is then a property of that group"
        },
        value: %Schema{
          description: "scalar, list (`in`, `nin`, `between`) or a cohort id (scope `cohort`)",
          nullable: true
        }
      },
      required: [:scope, :op],
      additionalProperties: false
    })
  end

  defmodule Series do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Query.Vocab
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "InsightSeries",
      type: :object,
      properties: %{
        event: %Schema{type: :string, minLength: 1, maxLength: 200},
        math: %Schema{type: :string, enum: Vocab.maths(), default: "total"},
        prop: %Schema{
          type: :string,
          maxLength: 200,
          nullable: true,
          description: "numeric event property for sum, avg, min, max, median, p90, p95, p99"
        },
        filters: %Schema{type: :array, items: Filter.schema(), nullable: true},
        label: %Schema{type: :string, maxLength: 100, nullable: true}
      },
      required: [:event],
      additionalProperties: false
    })
  end

  defmodule Breakdown do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Query.Vocab
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "InsightBreakdown",
      type: :object,
      properties: %{
        scope: %Schema{type: :string, enum: ~w(event user group)},
        prop: %Schema{type: :string, minLength: 1, maxLength: 200},
        group_type: %Schema{
          type: :string,
          maxLength: 64,
          nullable: true,
          description: "scope group: the group type name; `prop` is then a property of that group"
        },
        limit: %Schema{type: :integer, minimum: 1, nullable: true}
      },
      required: [:scope, :prop],
      additionalProperties: false
    })
  end

  defmodule Exclusion do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Query.Ast.Filter
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "InsightFunnelExclusion",
      type: :object,
      description:
        "an attempt that does `event` after reaching step `from_step` and before `to_step` (0-based) is broken",
      properties: %{
        event: %Schema{type: :string, minLength: 1, maxLength: 200},
        filters: %Schema{type: :array, items: Filter.schema(), nullable: true},
        from_step: %Schema{type: :integer, minimum: 0, nullable: true},
        to_step: %Schema{type: :integer, minimum: 1, nullable: true}
      },
      required: [:event],
      additionalProperties: false
    })
  end

  defmodule Funnel do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Query.Ast.Exclusion
    alias Ket.Query.Vocab
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "InsightFunnel",
      type: :object,
      description:
        "kind funnel: the steps are `series` (math total). `order`: ordered (other events may happen " <>
          "in between), strict (the next step must be the user's next event) or unordered. `window` is a " <>
          "rolling duration from the first step (01 §4.9: n × unit, month = 30 d, year = 365 d), inclusive.",
      properties: %{
        order: %Schema{type: :string, enum: ~w(ordered strict unordered), default: "ordered"},
        window: %Schema{
          type: :object,
          properties: %{
            value: %Schema{type: :integer, minimum: 1},
            unit: %Schema{type: :string, enum: Vocab.intervals()}
          },
          required: [:value, :unit],
          additionalProperties: false,
          nullable: true
        },
        exclusions: %Schema{type: :array, items: Exclusion.schema(), nullable: true}
      },
      additionalProperties: false
    })
  end

  defmodule PathPoint do
    @moduledoc false
    require OpenApiSpex
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "InsightPathPoint",
      type: :object,
      description:
        "a path node: `type` event (event name), page (`$pageview` pathname) or screen (`$screen` screen_name)",
      properties: %{
        type: %Schema{type: :string, enum: ~w(event page screen)},
        name: %Schema{type: :string, maxLength: 1024}
      },
      required: [:type, :name],
      additionalProperties: false
    })
  end

  defmodule Paths do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Query.Ast.PathPoint
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "InsightPaths",
      type: :object,
      description:
        "kind paths (takes no series): per session, the time-ordered nodes with consecutive repeats collapsed. " <>
          "`types` (default all): event = every event but `$pageview`/`$screen`, page = `$pageview` by " <>
          "pathname, screen = `$screen` by screen_name. `start`: paths begin at the session's first `start`; " <>
          "`end`: paths stop at the first `end` (sessions without it are dropped); with only `end`, the last " <>
          "`steps` nodes up to it. `steps` (2..20, default 5), `edge_limit` (1..50, default 50) top edges and " <>
          "nodes per level, the rest fold into `$other`.",
      properties: %{
        types: %Schema{
          type: :array,
          items: %Schema{type: :string, enum: ~w(event page screen)},
          minItems: 1,
          nullable: true
        },
        start: %{PathPoint.schema() | nullable: true},
        end: %{PathPoint.schema() | nullable: true},
        steps: %Schema{type: :integer, minimum: 2, maximum: 20, nullable: true},
        edge_limit: %Schema{type: :integer, minimum: 1, maximum: 50, nullable: true}
      },
      additionalProperties: false
    })
  end

  OpenApiSpex.schema(%{
    title: "InsightQuery",
    type: :object,
    properties: %{
      kind: %Schema{type: :string, enum: Vocab.kinds()},
      date_range: DateRange.schema(),
      interval: %Schema{type: :string, enum: Vocab.intervals(), nullable: true},
      series: %Schema{type: :array, items: Series.schema(), minItems: 1},
      formula: %Schema{
        type: :string,
        maxLength: 200,
        nullable: true,
        description: "arithmetic over series letters, `A / B`; A is the first series"
      },
      breakdown: %{Breakdown.schema() | nullable: true},
      funnel: %{Funnel.schema() | nullable: true},
      filters: %Schema{type: :array, items: Filter.schema(), nullable: true},
      aggregation_group_type: %Schema{
        type: :string,
        maxLength: 64,
        nullable: true,
        description:
          "count unique groups of this type instead of users (trends, funnel, retention, stickiness); " <>
            "events without that group are left out"
      },
      exclude_bots: %Schema{type: :boolean, nullable: true},
      exclude_test_accounts: %Schema{type: :boolean, nullable: true},
      compare: %Schema{type: :string, enum: ["previous_period"], nullable: true},
      correlation: %Schema{
        type: :object,
        nullable: true,
        description:
          "kind funnel_correlation (the funnel is `series` + `funnel`): `type` events (default) or " <>
            "properties (`props`: event or user properties whose values are correlated), `exclude_events` " <>
            "(left out of event correlation; the funnel's own events always are), `min_users` (default 3: " <>
            "users with the feature), `limit` (default 20: top results by |log odds ratio|)",
        properties: %{
          type: %Schema{type: :string, enum: ~w(events properties)},
          props: %Schema{
            type: :array,
            maxItems: 10,
            items: %Schema{
              type: :object,
              properties: %{
                scope: %Schema{type: :string, enum: ~w(event user)},
                prop: %Schema{type: :string, minLength: 1, maxLength: 200}
              },
              required: [:scope, :prop],
              additionalProperties: false
            },
            nullable: true
          },
          exclude_events: %Schema{
            type: :array,
            maxItems: 100,
            items: %Schema{type: :string, minLength: 1, maxLength: 200},
            nullable: true
          },
          min_users: %Schema{type: :integer, minimum: 1, nullable: true},
          limit: %Schema{type: :integer, minimum: 1, maximum: 100, nullable: true}
        },
        additionalProperties: false
      },
      retention: %Schema{
        type: :object,
        nullable: true,
        description:
          "kind retention: `type` first_time (default) or recurring, `periods` (default 8)",
        properties: %{
          type: %Schema{type: :string, enum: ~w(first_time recurring)},
          periods: %Schema{type: :integer, minimum: 1, maximum: 100}
        },
        additionalProperties: false
      },
      paths: %{Paths.schema() | nullable: true},
      sampling: %Schema{
        type: :number,
        minimum: 0.01,
        maximum: 0.99,
        nullable: true,
        description: "explicit sample fraction; only for math total and sum (scaled back up)"
      }
    },
    # series: required by every kind but paths (checked in `Ket.Query.Validate`)
    required: [:kind, :date_range],
    additionalProperties: false
  })

  @doc "Cast a string-keyed map to `%Ket.Query.Ast{}`; `{:error, %Ket.Error{}}` with `details.errors` otherwise."
  @spec cast(map) :: {:ok, t} | {:error, Ket.Error.t()}
  def cast(params) do
    case OpenApiSpex.cast_value(params, schema()) do
      {:ok, ast} ->
        {:ok, ast}

      {:error, errors} ->
        errors =
          for e <- errors,
              do: %{
                path: OpenApiSpex.Cast.Error.path_to_string(e),
                message: OpenApiSpex.Cast.Error.message(e)
              }

        {:error, Ket.Error.new(:invalid_input, "invalid insight query", %{errors: errors})}
    end
  end
end
