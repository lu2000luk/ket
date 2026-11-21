defmodule Ket.Ops.Insights.Handle do
  @moduledoc false
  # the async query handle Ops (`insights.query_result/cancel`, `sql.query_result/cancel`)
  alias Ket.Query.Ctx
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "QueryHandleInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        query_id: %Schema{type: :string, maxLength: 64, description: "`qry_` handle"}
      },
      required: [:env_id, :query_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "QueryHandleOutput",
      type: :object,
      properties: %{
        query_id: %Schema{type: :string},
        status: %Schema{type: :string, enum: ["running", "done", "failed", "cancelled"]},
        progress: %Schema{
          type: :object,
          description: "running: elapsed_ms, read_rows, total_rows_approx, fraction"
        },
        result: %Schema{type: :object, description: "done: the query's result"},
        error: %Schema{
          type: :object,
          description: "failed or cancelled: {code, message, details}"
        }
      },
      required: [:query_id, :status]
    })
  end

  @doc false
  # the env UUID the handles are keyed by
  def env(opts) do
    {:ok, ctx} = Ctx.new(env_id: opts[:target].env_id)
    ctx.env_id
  end
end
