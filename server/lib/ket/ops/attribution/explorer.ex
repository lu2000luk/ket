defmodule Ket.Ops.Attribution.ExplorerSchemas do
  @moduledoc false
  # the shared input of attribution.compare and attribution.paths (22 §10.5, #541)
  alias Ket.AdSpend.Explorer
  alias Ket.Ops.AdSpend.RoasSchemas
  alias Ket.Query.{Ast, Attribution}
  alias OpenApiSpex.Schema

  def input(group_bys, extra),
    do:
      RoasSchemas.env()
      |> Map.merge(%{
        date_range: Ast.DateRange.schema(),
        goal: %{
          RoasSchemas.goal()
          | description:
              "default the first ad spend default goal; " <> RoasSchemas.goal().description
        },
        group_by: %Schema{type: :string, enum: group_bys, description: "default channel"},
        lookback_days: %Schema{
          type: :integer,
          enum: Explorer.lookbacks(),
          description: "default 30"
        },
        half_life_days: Attribution.half_life_schema(),
        exclude_direct: %Schema{
          type: :boolean,
          description: "Direct sessions are no touch (default true)"
        },
        include_unattributed: %Schema{
          type: :boolean,
          description: "keep conversions without a touch (default false)"
        },
        repeat_conversions: %Schema{
          type: :boolean,
          description: "count every conversion (default false: the first per user in the range)"
        },
        filter_test_accounts: %Schema{type: :boolean, description: "default the ad spend setting"},
        filters: %Schema{
          type: :array,
          items: Ast.Filter.schema(),
          description: "on the conversions"
        },
        refresh: %Schema{type: :boolean, description: "skip the result cache"}
      })
      |> Map.merge(extra)

  def output(extra),
    do:
      Map.merge(
        %{
          goal: %Schema{type: :object, additionalProperties: true, description: "key, name, kind"},
          group_by: %Schema{type: :string},
          lookback_days: %Schema{type: :integer},
          half_life_days: %Schema{type: :integer},
          exclude_direct: %Schema{type: :boolean},
          include_unattributed: %Schema{type: :boolean},
          repeat_conversions: %Schema{type: :boolean},
          filter_test_accounts: %Schema{type: :boolean},
          currency: %Schema{type: :string},
          timezone: %Schema{type: :string},
          truncated: %Schema{
            type: :object,
            additionalProperties: true,
            description: "conversions and touchpoints over the caps of 500 per user, left out"
          },
          meta: %Schema{type: :object, additionalProperties: true}
        },
        extra
      )

  def base_example,
    do: %{
      goal: %{key: "purchase", name: "Purchase", kind: "event"},
      group_by: "channel",
      lookback_days: 30,
      half_life_days: 7,
      exclude_direct: true,
      include_unattributed: false,
      repeat_conversions: false,
      filter_test_accounts: true,
      currency: "USD",
      timezone: "UTC",
      truncated: %{conversions: 0, touchpoints: 0},
      meta: %{query_ms: 40, cached: false}
    }

  @doc false
  # one Explorer call with the env's settings and the report execution options
  def run(fun, actor, input, opts) do
    input = Map.from_struct(input)
    fun.(Ket.AdSpend.Roas.env(opts[:target].env_id), input, RoasSchemas.exec(actor, input, opts))
  end
end

defmodule Ket.Ops.Attribution.Compare do
  @moduledoc "Op `attribution.compare` (22 §10.5): every attribution model side by side for one goal."
  alias Ket.AdSpend.Explorer
  alias Ket.Ops.Attribution.ExplorerSchemas, as: S
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AttributionCompareInput",
      type: :object,
      properties:
        S.input(Explorer.compare_by(), %{
          limit: %Schema{
            type: :integer,
            minimum: 1,
            maximum: 200,
            description: "rows, default 50"
          }
        }),
      required: [:env_id, :date_range],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AttributionCompareOutput",
      type: :object,
      properties:
        S.output(%{
          models: %Schema{type: :array, items: %Schema{type: :string}},
          rows: %Schema{
            type: :array,
            items: %Schema{type: :object, additionalProperties: true},
            description:
              "key, label, the group_by fields (channel, source, campaign), visitors, influenced_visitors, " <>
                "influenced_conversions, models {model: {conversions, conversion_rate, value, share}}"
          },
          unattributed: %Schema{
            type: :object,
            additionalProperties: true,
            nullable: true,
            description: "with include_unattributed: models {model: {conversions, value, share}}"
          },
          totals: %Schema{
            type: :object,
            additionalProperties: true,
            description: "conversions, value, visitors"
          }
        }),
      required: [:models, :rows, :totals, :goal]
    })
  end

  use Ket.Op,
    name: "attribution.compare",
    summary: "Compare attribution models",
    description: """
    For one goal (default the first ad spend default goal; kinds event, saved, table), every attribution model
    (first_touch, last_touch, last_non_direct, linear, time_decay, position_based) side by side per group_by
    (channel, channel_source, source, campaign): conversions (credit sums), conversion_rate (conversions per
    visitor with a session of that value in date_range), value (the goal's value in the reporting currency) and
    share, plus influenced_visitors and influenced_conversions (any touch of that value in the lookback before a
    conversion, whatever its credit). Touches are the converting user's sessions within lookback_days (7, 14, 30,
    60, 90, 180; default 30), newest 500 per user. exclude_direct (default true) drops Direct sessions;
    include_unattributed (default false) adds conversions without a touch as unattributed; repeat_conversions
    (default false) counts every conversion, else the first per user; filter_test_accounts defaults to the ad
    spend setting.
    """,
    permission: "insights:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/attribution/compare"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          date_range: %{from: "-30d"},
          goal: %{name: "Purchase", event: "purchase"}
        },
        output:
          Map.merge(S.base_example(), %{
            models: ~w(first_touch last_touch last_non_direct linear time_decay position_based),
            rows: [
              %{
                key: "Paid Search",
                label: "Paid Search",
                channel: "Paid Search",
                visitors: 840,
                influenced_visitors: 52,
                influenced_conversions: 55,
                models: %{
                  "first_touch" => %{
                    conversions: 31,
                    conversion_rate: 0.0369,
                    value: 1860.0,
                    share: 0.5167
                  },
                  "linear" => %{
                    conversions: 36.5,
                    conversion_rate: 0.0435,
                    value: 2190.0,
                    share: 0.6083
                  }
                }
              }
            ],
            unattributed: nil,
            totals: %{conversions: 60, value: 3600.0, visitors: 2400}
          }),
        note: "purchases of the last 30 days by channel under every model"
      }
    ]

  @impl true
  def run(actor, input, opts), do: S.run(&Explorer.compare/3, actor, input, opts)
end

defmodule Ket.Ops.Attribution.Paths do
  @moduledoc "Op `attribution.paths` (22 §10.5): the top conversion paths of one goal."
  alias Ket.AdSpend.Explorer
  alias Ket.Ops.Attribution.ExplorerSchemas, as: S
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AttributionPathsInput",
      type: :object,
      properties:
        S.input(Explorer.paths_by(), %{
          lengths: %Schema{
            type: :array,
            items: %Schema{type: :integer, enum: [1, 2, 3, 4, 5]},
            minItems: 1,
            description: "path lengths to keep; 5 is 5 or more (default all)"
          },
          limit: %Schema{
            type: :integer,
            minimum: 1,
            maximum: 100,
            description: "paths, default 100"
          }
        }),
      required: [:env_id, :date_range],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AttributionPathsOutput",
      type: :object,
      properties:
        S.output(%{
          lengths: %Schema{type: :array, items: %Schema{type: :integer}},
          total_conversions: %Schema{
            type: :integer,
            description: "conversions with a path (and unattributed ones when included)"
          },
          paths: %Schema{
            type: :array,
            items: %Schema{type: :object, additionalProperties: true},
            description:
              "steps (oldest first, repeats folded), length, conversions, value, median_seconds, share"
          }
        }),
      required: [:paths, :total_conversions, :goal]
    })
  end

  use Ket.Op,
    name: "attribution.paths",
    summary: "Conversion paths",
    description: """
    For one goal (default the first ad spend default goal; kinds event, saved, and table with a user_id or
    distinct_id column), the top paths (limit, at most 100): the ordered channels, sources or campaigns
    (group_by) of the converting user's sessions within lookback_days (7, 14, 30, 60, 90, 180; default 30) before
    the conversion, consecutive repeats folded, with conversions, value (reporting currency), median_seconds from
    the first touch to the conversion and share of conversions. lengths filters by path length (1-4, 5 for 5 or
    more). exclude_direct (default true) drops Direct sessions; include_unattributed (default false) adds
    conversions without a touch as an empty path; repeat_conversions (default false) counts every conversion,
    else the first per user; filter_test_accounts defaults to the ad spend setting.
    """,
    permission: "insights:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/attribution/paths"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          date_range: %{from: "-30d"},
          goal: %{name: "Purchase", event: "purchase"},
          lengths: [2, 3]
        },
        output:
          Map.merge(S.base_example(), %{
            lengths: [2, 3],
            total_conversions: 60,
            paths: [
              %{
                steps: ["Organic Search", "Paid Search"],
                length: 2,
                conversions: 14,
                value: 840.0,
                median_seconds: 259_200.0,
                share: 0.2333
              }
            ]
          }),
        note: "two- and three-step purchase paths of the last 30 days"
      }
    ]

  @impl true
  def run(actor, input, opts), do: S.run(&Explorer.paths/3, actor, input, opts)
end
