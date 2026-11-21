defmodule Ket.Ops.Flags.ValidateExpression do
  @moduledoc "Op `flags.validate_expression` (05 §3.6, §16): compile a KEX expression, report KIR or errors."

  alias Ket.Flags.Expr
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsValidateExpressionInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        expression: %Schema{type: :string, maxLength: 4096, description: "KEX source"}
      },
      required: [:project_id, :expression],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsValidateExpressionOutput",
      type: :object,
      properties: %{
        valid: %Schema{type: :boolean},
        kir: %Schema{description: "Compiled KIR (05 §3.6) when valid", nullable: true},
        locality: %Schema{type: :string, enum: ["local", "server"], nullable: true},
        regex: %Schema{type: :object, description: "Regex table the KIR `re` nodes point into"},
        cohorts: %Schema{type: :array, items: %Schema{type: :string}},
        errors: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              line: %Schema{type: :integer},
              col: %Schema{type: :integer},
              message: %Schema{type: :string},
              hint: %Schema{type: :string, nullable: true}
            }
          }
        }
      },
      required: [:valid, :errors]
    })
  end

  use Ket.Op,
    name: "flags.validate_expression",
    summary: "Check a KEX targeting expression",
    description: """
    Parses and type-checks a KEX expression (the CEL-syntax subset used in flag rules, 05 §3) without saving
    anything. Valid: `valid: true`, the compiled KIR, its locality (`local` = server SDKs can evaluate it, `server`
    = needs data only Ket has, like geo, KV or behavioral cohorts), the regex table and referenced cohorts.
    Invalid: `valid: false` and `errors` with 1-based `line`/`col`, a message and an optional hint. Limits: 4 KB
    source, 500 nodes, nesting 32 (a flat `a + b + c` chain is not nesting), list literals of 1000 items.
    Cohort and layer references are not checked against stored cohorts and layers yet (every `inCohort` key is a
    server lookup, `inLayer` needs a stored layer); the `inLayer`/cohort checks are completed when flags storage
    lands (#63).
    """,
    permission: "flags:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/projects/:project_id/flags/validate_expression"},
    risk: :read,
    toolset: :flags,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          expression: "user.props.plan == \"pro\" && semver(app.version) >= semver(\"2.3.0\")"
        },
        output: %{
          valid: true,
          kir: [
            "and",
            ["eq", ["get", "user.props.plan"], "pro"],
            ["gte", ["semver", ["get", "app.version"]], ["semver", "2.3.0"]]
          ],
          locality: "local",
          regex: %{},
          cohorts: [],
          errors: []
        },
        note: "pro users on app 2.3.0 or later"
      }
    ]

  @impl true
  def run(_actor, input, _opts) do
    case Expr.compile(input.expression) do
      {:ok, c} ->
        {:ok,
         %{
           valid: true,
           kir: c.kir,
           locality: to_string(c.locality),
           regex: c.regex,
           cohorts: c.cohorts,
           errors: []
         }}

      {:error, e} ->
        {:ok, %{valid: false, kir: nil, locality: nil, regex: %{}, cohorts: [], errors: [e]}}
    end
  end
end
