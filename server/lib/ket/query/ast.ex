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
        limit: %Schema{type: :integer, minimum: 1, nullable: true}
      },
      required: [:scope, :prop],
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
      filters: %Schema{type: :array, items: Filter.schema(), nullable: true},
      exclude_bots: %Schema{type: :boolean, nullable: true},
      exclude_test_accounts: %Schema{type: :boolean, nullable: true},
      compare: %Schema{type: :string, enum: ["previous_period"], nullable: true},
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
      sampling: %Schema{
        type: :number,
        minimum: 0.01,
        maximum: 0.99,
        nullable: true,
        description: "explicit sample fraction; only for math total and sum (scaled back up)"
      }
    },
    required: [:kind, :date_range, :series],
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
