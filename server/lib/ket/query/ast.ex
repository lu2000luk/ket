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
          description:
            "numeric event property for sum, avg, min, max, median, p75, p90, p95, p99; optional for " <>
              "the per_user_* maths (then the per-user value is the sum of it instead of the event count)"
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
        exclusions: %Schema{type: :array, items: Exclusion.schema(), nullable: true},
        viz: %Schema{
          type: :string,
          enum: ~w(steps time_to_convert trends),
          nullable: true,
          description:
            "steps (default): users per step; time_to_convert: a histogram of the seconds from step " <>
              "`from_step` to `to_step` of the users who reached `to_step`; trends: per `interval` bucket " <>
              "of the attempt's first step, users who entered and who reached `to_step`"
        },
        from_step: %Schema{type: :integer, minimum: 0, nullable: true},
        to_step: %Schema{type: :integer, minimum: 1, nullable: true},
        bins: %Schema{type: :integer, minimum: 1, maximum: 100, nullable: true},
        bin_seconds: %Schema{type: :integer, minimum: 1, nullable: true},
        breakdown_attribution: %Schema{
          type: :string,
          enum: ~w(first_touch last_touch step),
          nullable: true,
          description:
            "the event a breakdown value is read from: the user's first first-step event (default), " <>
              "the last step the attempt reached, or step `attribution_step`"
        },
        attribution_step: %Schema{type: :integer, minimum: 0, nullable: true}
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
        edge_limit: %Schema{type: :integer, minimum: 1, maximum: 50, nullable: true},
        per: %Schema{
          type: :string,
          enum: ~w(session user),
          nullable: true,
          description: "one path per session (default) or per canonical user over the range"
        },
        cleaning: %Schema{
          type: :array,
          maxItems: 20,
          nullable: true,
          description:
            "applied in order to every node name: `regex` matches are replaced by `alias`",
          items: %Schema{
            type: :object,
            properties: %{
              regex: %Schema{type: :string, minLength: 1, maxLength: 256},
              alias: %Schema{type: :string, maxLength: 256}
            },
            required: [:regex, :alias],
            additionalProperties: false
          }
        },
        groupings: %Schema{
          type: :array,
          maxItems: 20,
          nullable: true,
          items: %Schema{type: :string, minLength: 1, maxLength: 256},
          description:
            "wildcard groups: a name matching `/product/*` (`*` = any text) becomes that pattern"
        },
        exclude: %Schema{
          type: :array,
          maxItems: 50,
          nullable: true,
          items: PathPoint.schema(),
          description:
            "nodes dropped before repeats collapse (matched after cleaning and grouping)"
        },
        window: %Schema{
          type: :object,
          nullable: true,
          description:
            "with `start` (or only `end`), only nodes within this time after (before) it",
          properties: %{
            value: %Schema{type: :integer, minimum: 1},
            unit: %Schema{type: :string, enum: ~w(minute hour day week)}
          },
          required: [:value, :unit],
          additionalProperties: false
        },
        min_edge_weight: %Schema{type: :integer, minimum: 1, nullable: true},
        max_edge_weight: %Schema{type: :integer, minimum: 1, nullable: true},
        funnel_step: %Schema{
          type: :integer,
          minimum: 1,
          nullable: true,
          description:
            "paths around a funnel (`series` + `funnel` as in kind funnel, one path per user): step k >= 1"
        },
        funnel_mode: %Schema{
          type: :string,
          enum: ~w(between dropoff after before),
          nullable: true,
          description:
            "between (default): from step k-1 to step k of users who reached k; dropoff: after step k-1 " <>
              "of users who did not reach k; after / before: the funnel window after / before step k of " <>
              "users who reached it"
        }
      },
      additionalProperties: false
    })
  end

  defmodule TimeHeatmap do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Query.Ast.Filter
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "InsightTimeHeatmap",
      type: :object,
      description:
        "kind time_heatmap (one series; `$any` = every event): `axes` weekday_hour (default, 7 x 24), " <>
          "monthday_hour (31 x 24), date_hour (dates x 24, <= 92 days) or calendar (ISO weeks x 7 weekdays, " <>
          "<= 3 years); `aggregate` sum (default) or average (per occurrence of the cell); `timezone` project " <>
          "(default), viewer (the zone in date_range.timezone) or an IANA name; `segments` (<= 6, one scan): " <>
          "named extra filters plus `bots` exclude (default), include or only. `week_start`, `scale` and " <>
          "`weekend` (ISO days, default [6, 7]) are display options; `weekend` also steers the summary.",
      properties: %{
        axes: %Schema{type: :string, enum: ~w(weekday_hour monthday_hour date_hour calendar)},
        aggregate: %Schema{type: :string, enum: ~w(sum average)},
        timezone: %Schema{type: :string, maxLength: 64},
        week_start: %Schema{type: :string, enum: ~w(locale monday sunday saturday)},
        scale: %Schema{type: :string, enum: ~w(sqrt linear log)},
        marginals: %Schema{type: :boolean},
        summary: %Schema{type: :boolean},
        weekend: %Schema{
          type: :array,
          maxItems: 7,
          items: %Schema{type: :integer, minimum: 1, maximum: 7}
        },
        segments: %Schema{
          type: :array,
          maxItems: 6,
          items: %Schema{
            type: :object,
            properties: %{
              key: %Schema{type: :string, minLength: 1, maxLength: 32},
              label: %Schema{type: :string, maxLength: 100, nullable: true},
              bots: %Schema{type: :string, enum: ~w(exclude include only), nullable: true},
              filters: %Schema{type: :array, items: Filter.schema(), nullable: true}
            },
            required: [:key],
            additionalProperties: false
          }
        }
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
      source: %Schema{
        type: :string,
        maxLength: 72,
        pattern:
          "^(sdk|all|import:[a-z][a-z0-9_]{0,31}|int_[0-9a-z]{26}|peer:int_[0-9a-z]{26}(/env_[0-9a-z]{26})?)$",
        nullable: true,
        description:
          "which collector's events count (12 §9.4): sdk (Ket's SDKs), all, import:<kind> (posthog, umami, " <>
            "matomo), one import integration `int_...`, or a connected Ket instance " <>
            "(`peer:int_.../env_...`, asked live; `insights.sources` lists them); default the environment's " <>
            "primary analytics source"
      },
      compare: %Schema{type: :string, enum: ["previous_period"], nullable: true},
      compare_to: %Schema{
        type: :string,
        maxLength: 16,
        nullable: true,
        description:
          "compare with the same range shifted back by a relative amount (`-1y`, `-4w`, `-1M`, `-7d`) " <>
            "instead of the previous period; kinds that take `compare`"
      },
      trends: %Schema{
        type: :object,
        nullable: true,
        description:
          "kind trends display: `display` linear (default) or cumulative (running total; for unique_users " <>
            "and dau the distinct actors so far), `smoothing` (1..30: trailing moving average over that " <>
            "many buckets, default 1 = none)",
        properties: %{
          display: %Schema{type: :string, enum: ~w(linear cumulative)},
          smoothing: %Schema{type: :integer, minimum: 1, maximum: 30}
        },
        additionalProperties: false
      },
      auto_sampling: %Schema{
        type: :boolean,
        nullable: true,
        description:
          "default true: above the sampling threshold of estimated rows (02 §10.4) a query that may be " <>
            "sampled reads SAMPLE 0.1 and says so in meta (`auto_sampled`); false opts out"
      },
      correlation: %Schema{
        type: :object,
        nullable: true,
        description:
          "kind funnel_correlation (the funnel is `series` + `funnel`): `type` events (default) or " <>
            "properties (`props`: event or user properties whose values are correlated), `exclude_events` " <>
            "(left out of event correlation; the funnel's own events always are), `min_users` (default 3: " <>
            "users with the feature), `limit` (default 20: top results by |log odds ratio|); " <>
            "type user_properties: every user property (the `max_props` most common keys, default 50). " <>
            "`max_p_value` drops results above it, `exclude` drops property values (or whole " <>
            "properties without `value`), `target_step` counts reaching that step (0-based) as converting",
        properties: %{
          type: %Schema{type: :string, enum: ~w(events properties user_properties)},
          max_p_value: %Schema{type: :number, minimum: 0, maximum: 1, nullable: true},
          target_step: %Schema{type: :integer, minimum: 1, nullable: true},
          max_props: %Schema{type: :integer, minimum: 1, maximum: 200, nullable: true},
          exclude: %Schema{
            type: :array,
            maxItems: 100,
            nullable: true,
            items: %Schema{
              type: :object,
              properties: %{
                scope: %Schema{type: :string, enum: ~w(event user)},
                prop: %Schema{type: :string, minLength: 1, maxLength: 200},
                value: %Schema{type: :string, maxLength: 1024, nullable: true}
              },
              required: [:scope, :prop],
              additionalProperties: false
            }
          },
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
          "kind retention: `type` first_time (default) or recurring, `periods` (default 8), " <>
            "`cumulative` (a return in period k or later counts for k), `brackets` (sizes of the " <>
            "columns after period 0, in periods: [1, 2, 4] = periods 1, 2-3, 4-7; replaces `periods`)",
        properties: %{
          type: %Schema{type: :string, enum: ~w(first_time recurring)},
          periods: %Schema{type: :integer, minimum: 1, maximum: 100},
          cumulative: %Schema{type: :boolean, nullable: true},
          brackets: %Schema{
            type: :array,
            minItems: 1,
            maxItems: 99,
            items: %Schema{type: :integer, minimum: 1, maximum: 99},
            nullable: true
          }
        },
        additionalProperties: false
      },
      paths: %{Paths.schema() | nullable: true},
      time_heatmap: %{TimeHeatmap.schema() | nullable: true},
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
