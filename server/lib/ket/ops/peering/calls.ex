defmodule Ket.Ops.Peering.Calls do
  @moduledoc false
  # what the Ops that call a peer have in common (21 §9.3)
  alias Ket.{Actor, Authz, Error, Integrations}
  alias Ket.Ops.Peering.{PeerView, Schemas}
  alias Ket.Peering.Remote
  alias OpenApiSpex.Schema

  @doc false
  def install(target, ref) do
    with {:ok, i} <- PeerView.integration(target, ref),
         do: Integrations.resolved(i, target.env_id)
  end

  @doc false
  # a script's grant on the peer is its `ketPeers` capability (21 §10); the share decides the rest
  def allowed(%Actor{kind: :script}, _target, _perms), do: :ok

  def allowed(actor, target, perms) do
    case actor
         |> Authz.missing(perms, target)
         |> Enum.concat(agent_pii(actor, perms))
         |> Enum.uniq() do
      [] ->
        :ok

      missing ->
        {:error,
         Error.new(
           :forbidden,
           "missing permission #{Enum.join(missing, ", ")} in this environment",
           %{
             permission: hd(missing)
           }
         )}
    end
  end

  # 07 §5.14 control 4: the agent never reads raw personal data
  defp agent_pii(%Actor{kind: :agent}, perms), do: Enum.filter(perms, &(&1 == "pii:read"))
  defp agent_pii(_actor, _perms), do: []

  @doc false
  # what reading unmasked values takes here; a script's capability was granted by an admin (as `sql.query`)
  def pii(%Actor{kind: :script}), do: []
  def pii(_actor), do: ["pii:read"]

  @doc false
  # the risk of a peer's Op: its word for it, but a read only when this version knows the Op as a read too
  def risk(%{"risk" => "read", "name" => name}) do
    case Ket.Ops.fetch(name) do
      {:ok, op} -> to_string(op.risk)
      :error -> "write"
    end
  end

  def risk(%{"risk" => risk}), do: risk

  @doc false
  def remote_env,
    do: %Schema{
      type: :string,
      maxLength: 200,
      description:
        "environment of the other instance: id, slug or `<project>/<env>` slugs; not needed when the share reaches one"
    }

  @doc false
  def timeout,
    do: %Schema{
      type: :integer,
      minimum: 1000,
      maximum: 600_000,
      description: "how long to wait for the answer; default KET_PEERING_CALL_TIMEOUT_MS (60000)"
    }

  @doc false
  def input(title, props, required),
    do:
      Schemas.input(
        title,
        Schemas.env()
        |> Map.merge(%{integration: Schemas.integration_ref(), timeout_ms: timeout()})
        |> Map.merge(props),
        [:env_id, :integration | required]
      )

  @doc false
  # an analytics query on the peer; `opts`: those of the Op's run/3, `perms`: what it takes here
  def query(actor, input, opts, perms, body) do
    target = opts[:target]

    with :ok <- allowed(actor, target, perms),
         {:ok, inst} <- install(target, input.integration),
         {:ok, env} <- Remote.env(inst, input.env),
         {:ok, %{"result" => %{} = r}} <-
           Remote.post(
             inst,
             "query",
             Map.put(body, :env_id, env),
             if(ms = wait_ms(input, opts), do: [timeout: ms], else: [])
           ) do
      {:ok, r, env}
    else
      {:ok, _} ->
        {:error, Error.new(:upstream_error, "the other Ket instance answered no result")}

      error ->
        error
    end
  end

  @doc false
  # a hook's deadline (`Ket.Peering.Script`) may be under the Op's shortest timeout_ms
  def wait_ms(input, opts), do: opts[:peer_timeout_ms] || input.timeout_ms

  @doc false
  # an insight whose `source` is a peer (`Ket.Peering.Federated.insight_sources/1`): the result `insights.query` gives,
  # for the permission `insights.query` takes, so a public dashboard link shows it as it shows a local one
  def insight(%Actor{kind: :peer}, "peer:" <> _, _ast, _opts),
    do:
      {:error,
       Error.new(
         :forbidden,
         "a share does not reach the other Ket instances connected to this one: leave out source, or ask that instance's admin for a share",
         %{reason: "peer_source"}
       )}

  # a script's grant is per peer (`ketPeers`), which only `utils.ket.connect` checks
  def insight(%Actor{kind: :script}, "peer:" <> _, _ast, _opts),
    do:
      {:error,
       Error.new(
         :forbidden,
         "a script asks another Ket instance through its ketPeers capability: leave out source and use utils.ket.connect(name).op(\"insights.query\", { ... })",
         %{reason: "peer_source"}
       )}

  def insight(actor, "peer:" <> ref, ast, opts) do
    [integration | env] = String.split(ref, "/", parts: 2)
    input = %{integration: integration, env: List.first(env), timeout_ms: nil}
    ast = Map.drop(ast, [:source, "source"])

    with {:ok, r, _env} <- query(actor, input, opts, ["insights:read"], %{insight: ast}),
         do: {:ok, atoms(r)}
  end

  # the readers of a result (annotations, digests) match on this instance's own keys
  defp atoms(%{} = m), do: Map.new(m, fn {k, v} -> {atom(k), atoms(v)} end)
  defp atoms(l) when is_list(l), do: Enum.map(l, &atoms/1)
  defp atoms(v), do: v

  defp atom(k) do
    String.to_existing_atom(k)
  rescue
    ArgumentError -> k
  end
end

defmodule Ket.Ops.Peering.PeersOp do
  @moduledoc "Op `ket_peers.op` (21 §9.3): runs an Op of another Ket instance."
  alias Ket.Ops.Peering.{Calls, PeerView, Schemas}
  alias Ket.Peering.{Peers, Remote}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Calls.input(
        "KetPeersOpInput",
        %{
          op: %Schema{
            type: :string,
            minLength: 1,
            maxLength: 128,
            description: "an Op of ket_peers.ops"
          },
          input: %Schema{
            type: :object,
            additionalProperties: true,
            description:
              "its input, with the ids of the other instance (ket_peers.ops: peer.environments has them); fields it does not know are left out"
          },
          wait: %Schema{
            type: :boolean,
            description:
              "a long run: wait for its end, at most timeout_ms; else its handle comes back"
          }
        },
        [:op]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.output("KetPeersOpOutput", %{
        result: %Schema{description: "the Op's output, by the output_schema of ket_peers.ops"}
      })
    )
  end

  use Ket.Op,
    name: "ket_peers.op",
    summary: "Run an Op of a connected Ket instance",
    description: """
    Runs an Op on the other instance behind a ket integration and returns its output. ket_peers.ops lists the Ops its
    share allows, their risk and, with schemas: true, their input. The other side checks the call: its share decides
    projects, environments, data kinds, writes and masking, and its audit log has the call. Here it needs the Op's own
    permission in this environment too, integrations:write when the Op is not a read, and pii:read when the share
    gives unmasked personal data. An Op that writes asks a model for a confirmation. A run that takes long answers
    its handle; wait: true waits for the end.
    """,
    permission: "integrations:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/ket_peers/:integration/op"},
    # that of the peer's Op: `writes?/2` (`Ket.Ops` asks it for the confirmation)
    risk: :read,
    audit_read: true,
    toolset: :peering,
    examples: [
      %{
        input: %{
          env_id: Schemas.ids().env_id,
          integration: "partner",
          op: "flags.list",
          input: %{env_id: "env_01h455vb4pex5vsknk084sn02r"}
        },
        output: %{result: %{"flags" => []}},
        note: "the partner's flags"
      }
    ]

  @doc false
  # whether the peer's Op does more than read; an Op the peer does not have fails in `run/3`
  def writes?(target, input) do
    with {:ok, i} <- PeerView.integration(target, input.integration),
         %{spec: spec} <- Peers.op_schema(i.id, input.op) do
      Calls.risk(spec) != "read"
    else
      _ -> false
    end
  end

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]

    with {:ok, inst} <- Calls.install(t, input.integration),
         {:ok, schema} <- Remote.schema(inst, input.op),
         risk = Calls.risk(schema.spec),
         :ok <- Calls.allowed(actor, t, needs(actor, input.op, risk, raw?(inst))),
         {:ok, result} <-
           Remote.op(inst, input.op, input.input || %{},
             wait: input.wait == true,
             timeout: Calls.wait_ms(input, opts)
           ) do
      # not the input: it is the peer's to redact
      {:ok, %{result: result},
       %{integration: [nil, inst.name], op: [nil, input.op], risk: [nil, risk]}}
    end
  end

  # an Op this version does not have: the permission of the integration itself
  defp needs(actor, name, risk, raw?) do
    local =
      case Ket.Ops.fetch(name) do
        {:ok, op} -> op
        :error -> nil
      end

    if(risk == "read", do: [], else: ["integrations:write"]) ++
      if(local, do: [local.permission], else: []) ++
      if(raw? and (local == nil or local.pii_output), do: Calls.pii(actor), else: [])
  end

  defp raw?(inst) do
    case Peers.get(inst.id) do
      %{hello: %{"share" => %{"pii" => "masked"}}} -> false
      _ -> true
    end
  end
end

defmodule Ket.Ops.Peering.PeersSQL do
  @moduledoc "Op `ket_peers.sql` (21 §9.1): SQL on another Ket instance."
  alias Ket.Ops.Peering.{Calls, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Calls.input(
        "KetPeersSqlInput",
        %{
          env: Calls.remote_env(),
          query: %Schema{
            type: :string,
            minLength: 1,
            maxLength: 65_536,
            description: "one SELECT (or WITH … SELECT)"
          },
          dialect: %Schema{
            type: :string,
            enum: ~w(ketql clickhouse duckdb doris),
            description:
              "ketql (default) runs on any backend; else the other instance's analytics_backend"
          },
          params: %Schema{
            type: :object,
            additionalProperties: true,
            description: "values of the query's `{name:Type}` parameters"
          }
        },
        [:query]
      )
    )
  end

  use Ket.Op,
    name: "ket_peers.sql",
    summary: "Run SQL on a connected Ket instance",
    description: """
    Runs one read-only SELECT (KetQL, or the SQL of the other instance's analytics backend) on the shared data of
    another Ket instance, live. The views are those of sql.query (events, users, sessions, ...), only for the data
    kinds the share gives; rows its row filters leave out never come back. The share needs sql on and pii raw. Needs
    analytics:read and, because values come unmasked, pii:read here.
    """,
    permission: "integrations:read",
    scope: :environment,
    input: Input,
    output: Ket.Ops.SQL.Query.Output,
    http: {:post, "/api/v1/environments/:env_id/ket_peers/:integration/sql"},
    risk: :read,
    audit_read: true,
    toolset: :peering,
    examples: [
      %{
        input: %{
          env_id: Schemas.ids().env_id,
          integration: "partner",
          env: "shop/production",
          query: "SELECT event, count() AS n FROM events GROUP BY event ORDER BY n DESC"
        },
        output: %{
          columns: [%{name: "event", type: "String"}, %{name: "n", type: "UInt64"}],
          rows: [["purchase", 512]],
          sql: "SELECT event, count() AS n FROM events GROUP BY event ORDER BY n DESC",
          meta: %{query_ms: 31, truncated: false}
        },
        note: "the partner's events by name"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    sql =
      input
      |> Map.take([:query, :dialect, :params])
      |> Map.reject(fn {_, v} -> v == nil end)

    with {:ok, r, env} <-
           Calls.query(actor, input, opts, ["analytics:read" | Calls.pii(actor)], %{sql: sql}) do
      {
        :ok,
        %{
          columns: r["columns"] || [],
          rows: r["rows"] || [],
          sql: r["sql"],
          meta: r["meta"] || %{}
        },
        # the hash, not the text, as `sql.query`
        %{
          integration: [nil, input.integration],
          env: [nil, env],
          query_sha256: [nil, :sha256 |> :crypto.hash(input.query) |> Base.encode16(case: :lower)],
          rows: [nil, length(r["rows"] || [])]
        }
      }
    end
  end
end

defmodule Ket.Ops.Peering.PeersQuery do
  @moduledoc "Op `ket_peers.query` (21 §9.1): an insight on another Ket instance."
  alias Ket.Ops.Peering.{Calls, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Calls.input(
        "KetPeersQueryInput",
        %{
          env: Calls.remote_env(),
          insight: %Schema{
            type: :object,
            additionalProperties: true,
            description: "an insights.query input without env_id"
          }
        },
        [:insight]
      )
    )
  end

  use Ket.Op,
    name: "ket_peers.query",
    summary: "Run an insight on a connected Ket instance",
    description: """
    Runs one insight (trends, funnel, retention, ...; the AST of insights.query) on the shared events of another Ket
    instance, live, and answers what insights.query answers. The share must give events, and users for user
    properties; rows its row filters leave out are not counted. With a masked share an insight that breaks down or
    filters by a personal property is refused. Needs analytics:read here.
    """,
    permission: "integrations:read",
    scope: :environment,
    input: Input,
    output: Ket.Ops.Insights.Query.Output,
    http: {:post, "/api/v1/environments/:env_id/ket_peers/:integration/query"},
    risk: :read,
    toolset: :peering,
    examples: [
      %{
        input: %{
          env_id: Schemas.ids().env_id,
          integration: "partner",
          insight: %{kind: "trends", date_range: %{from: "-7d"}, series: [%{event: "purchase"}]}
        },
        output: %{
          kind: "trends",
          interval: "day",
          timezone: "UTC",
          series: [%{label: "purchase", data: [12, 9]}],
          meta: %{query_ms: 18}
        },
        note: "purchases of the partner's shop"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, r, _env} <-
           Calls.query(actor, input, opts, ["analytics:read"], %{insight: input.insight}),
         do: {:ok, r}
  end
end
