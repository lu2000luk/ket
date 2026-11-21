defmodule Ket.Ops.Connectors.Query do
  @moduledoc """
  Op `connectors.query` (03 §12.5, 07 §3): the app-API twin of the `appdb.query` bridge op, under the same mode,
  caps and drivers. Read access needs `connectors:read`, write access also `connectors:write` and a `read_write`
  config. MCP and agent actors need the project setting `connector_settings.model_queries` (OD-70, off by
  default) and always read, at most 200 rows. Every call writes an audit entry (connector, kind_op, access,
  outcome, a sha256 of the payload; never the payload).
  """

  alias Ket.{Actor, Error}
  alias Ket.Ops.Connectors.Connector
  alias OpenApiSpex.Schema

  @model_rows 200

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ConnectorsQueryInput",
      type: :object,
      properties:
        Connector.env_property()
        |> Map.merge(Connector.id_property())
        |> Map.merge(%{
          kind_op: %Schema{
            type: :string,
            maxLength: 64,
            description:
              "postgres: sql.query; redis: a command helper (get, mget, hgetall, scan, set, ...), command or pipeline"
          },
          payload: %Schema{
            type: :object,
            additionalProperties: true,
            description: "sql.query: {sql, params}; redis: {args: [...]}"
          },
          access: %Schema{
            type: :string,
            enum: ["read", "write"],
            description: "default read; write needs connectors:write and a read_write config"
          },
          timeout_ms: %Schema{type: :integer, minimum: 1, maximum: 60_000},
          max_rows: %Schema{type: :integer, minimum: 1, maximum: 10_000},
          cache_ttl_ms: %Schema{
            type: :integer,
            minimum: 1,
            maximum: 300_000,
            description: "read access only: serve the same query from this node's cache"
          }
        }),
      required: [:env_id, :id, :kind_op],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ConnectorsQueryOutput",
      type: :object,
      properties: %{
        result: %Schema{
          description:
            "the kind's result: sql.query {columns, rows, rowCount, truncated, command}; redis the reply"
        }
      }
    })
  end

  use Ket.Op,
    name: "connectors.query",
    summary: "Query an app-DB connector",
    description: """
    Runs one query on a connector's database in this environment, like a script's utils.app.db(name): postgres
    kind_op sql.query with {sql, params} (rows as objects, cut at max_rows, default 1000, or 4 MiB with truncated
    true); redis a command helper with {args} (read allowlist; set/del/... need write access). Read access runs
    in a read-only transaction even on a read_write connector. Errors: forbidden (read-only, command not
    allowed), connector_error, deadline_exceeded, rate_limited (connector_busy), unavailable (not configured,
    disabled, circuit open). For MCP and the agent only when the project enabled model queries; read only, 200
    rows.
    """,
    permission: "connectors:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/connectors/:id/query"},
    # :read so the customer DB call never holds an app-DB write transaction; audited by run/3 itself
    risk: :read,
    toolset: :connectors,
    pii_output: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "main",
          kind_op: "sql.query",
          payload: %{"sql" => "SELECT id, plan FROM accounts WHERE id = $1", "params" => [42]}
        },
        output: %{
          result: %{
            columns: ["id", "plan"],
            rows: [%{"id" => 42, "plan" => "pro"}],
            rowCount: 1,
            truncated: false,
            command: "select"
          }
        },
        note: "one row"
      },
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "cache",
          kind_op: "hgetall",
          payload: %{"args" => ["user:42"]}
        },
        output: %{result: %{"plan" => "pro", "seats" => "5"}},
        note: "redis hash"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]

    with {:ok, access, max_rows} <- limits(actor, input, target),
         {:ok, c} <- Ket.Connectors.get(target, input.id) do
      result =
        Ket.Connectors.query(target, c, input.kind_op, input.payload || %{},
          access: access,
          timeout_ms: input.timeout_ms,
          max_rows: max_rows,
          cache_ttl_ms: input.cache_ttl_ms
        )

      audit(actor, target, c, input, access, result, opts)

      with {:ok, data} <- result, do: {:ok, %{result: data}}
    end
  end

  defp limits(%Actor{kind: kind}, input, target) when kind in [:mcp, :agent] do
    cond do
      input.access == "write" ->
        {:error, Error.new(:forbidden, "models run connectors.query read-only (OD-70)")}

      not model_queries?(target) ->
        {:error,
         Error.new(
           :forbidden,
           "connectors.query is off for models in this project; a human can enable connector_settings.model_queries",
           %{reason: "model_queries_off"}
         )}

      true ->
        {:ok, :read, min(input.max_rows || @model_rows, @model_rows)}
    end
  end

  defp limits(actor, %{access: "write"} = input, target) do
    if Ket.Authz.can?(actor, "connectors:write", target),
      do: {:ok, :write, input.max_rows},
      else:
        {:error,
         Error.new(:forbidden, "write access needs connectors:write", %{
           permission: "connectors:write"
         })}
  end

  defp limits(_actor, input, _target), do: {:ok, :read, input.max_rows}

  defp model_queries?(target) do
    match?({:ok, %{model_queries: true}}, Ket.Connectors.settings(target.project_id))
  end

  defp audit(actor, target, c, input, access, result, opts) do
    digest =
      :crypto.hash(:sha256, Jason.encode!(input.payload || %{})) |> Base.encode16(case: :lower)

    outcome =
      case result do
        {:ok, _} -> "ok"
        {:error, %Error{code: code}} -> to_string(code)
      end

    Ket.Audit.record(%{
      org_id: target.org_id,
      project_id: target.project_id,
      env_id: target.env_id,
      actor_kind: Atom.to_string(actor.kind),
      actor_id: actor.id,
      on_behalf_of: actor.on_behalf_of,
      op: "connectors.query",
      resource_type: "connectors",
      resource_id: c.id,
      changes: %{
        connector: [nil, c.name],
        kind_op: [nil, input.kind_op],
        access: [nil, to_string(access)],
        outcome: [nil, outcome],
        payload_sha256: [nil, digest]
      },
      request_id: actor.request_id,
      ip: opts[:ip],
      user_agent: opts[:user_agent]
    })
  end
end
