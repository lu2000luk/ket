defmodule Ket.Ops.Catalog do
  @moduledoc """
  The model-facing view of the Op registry (07 §2.3): one tool definition per Op whose `exposure` has `:mcp`, for
  MCP `tools/list` and the meta-tools (`ops.search`, `ops.describe`; 07 §2.4), later the agent.

  A tool is `%{name, title, description, inputSchema, outputSchema?, annotations, _meta}` in MCP shape (string
  keys, JSON-ready): `name` = op name with `.` → `_`, `title` = the summary, `description` = summary, description,
  risk and permission, one example input. `inputSchema` is JSON Schema 2020-12 from the Op's OpenApiSpex input
  (module refs inlined, `nullable` → a `"null"` type, `sensitive_inputs` removed, `org_id` optional because MCP
  fills it from the token's org). `outputSchema` (object outputs only) is deliberately loose: types without
  `required`, enums or formats, every value may be null, since outputs are not cast against their schema and a
  client validates `structuredContent` against it. Order: toolset, then name (deterministic for prompt caches).
  Annotations follow `risk` (`readOnlyHint` = read, `destructiveHint` = destructive/irreversible,
  `openWorldHint` = egress, `idempotentHint` = the Op's `idempotent`).

  Built once per node into `:persistent_term` (the registry is compile-time).
  """
  alias Ket.{Actor, Authz, Op}
  alias OpenApiSpex.Schema

  @key {__MODULE__, :tools}

  @doc "Every MCP-exposed tool, in registry order."
  @spec tools() :: [map()]
  def tools do
    case :persistent_term.get(@key, nil) do
      nil ->
        pairs = for op <- Ket.Ops.all(), :mcp in op.exposure, do: {tool(op), op}
        by_name = Map.new(pairs, fn {t, op} -> {t["name"], {t, op}} end)
        # `a_b.c` and `a.b_c` would share a tool name
        if map_size(by_name) != length(pairs), do: raise("duplicate MCP tool names")
        tools = Enum.map(pairs, &elem(&1, 0))
        :persistent_term.put(@key, {tools, by_name})
        tools

      {tools, _} ->
        tools
    end
  end

  @doc "The tool named `name` (`flags_list`; the op name `flags.list` works too) and its Op."
  @spec fetch(String.t()) :: {:ok, map(), Op.t()} | :error
  def fetch(name) when is_binary(name) do
    tools()
    {_, by_name} = :persistent_term.get(@key)

    case Map.fetch(by_name, String.replace(name, ".", "_")) do
      {:ok, {tool, op}} -> {:ok, tool, op}
      :error -> :error
    end
  end

  def fetch(_name), do: :error

  @doc """
  Whether `actor`'s token reaches `op` at all: its scopes cover the permission (07 §4.11 hierarchy) and, for a key
  with R-19 grants, some grant does. `tools/list` omits the rest; RBAC is still checked per call by `Ket.Ops.run/4`.
  """
  @spec visible?(Actor.t(), Op.t()) :: boolean()
  def visible?(%Actor{} = actor, op),
    do: scoped?(actor, op.permission) and Authz.any_grant?(actor, op.permission)

  @doc "Whether the actor's token scopes cover `perm` (a call needing more is an `insufficient_scope` step-up)."
  @spec scoped?(Actor.t(), String.t()) :: boolean()
  def scoped?(%Actor{scopes: :all}, _perm), do: true
  def scoped?(%Actor{scopes: scopes}, perm), do: Enum.any?(scopes, &Authz.covers?(&1, perm))

  @doc """
  BM25-ranked tools for `query` among those `actor` sees (07 §2.4 `ops_search`): `[%{name, title, summary, risk,
  toolset}]`, optionally one `toolset`.
  """
  @spec search(Actor.t() | nil, String.t(), String.t() | nil, pos_integer()) :: [map()]
  def search(actor, query, toolset, limit) do
    terms = query |> tokens() |> Enum.uniq()

    tools()
    {_, by_name} = :persistent_term.get(@key)

    docs =
      for {name, {tool, op}} <- Enum.sort(by_name),
          toolset in [nil, ""] or to_string(op.toolset) == toolset,
          actor == nil or visible?(actor, op),
          do: {tool, op, Enum.frequencies(tokens("#{name} #{op.summary} #{op.description}"))}

    n = max(length(docs), 1)

    avg =
      max(Enum.sum(Enum.map(docs, fn {_, _, tf} -> tf |> Map.values() |> Enum.sum() end)) / n, 1)

    df = docs |> Enum.flat_map(fn {_, _, tf} -> Map.keys(tf) end) |> Enum.frequencies()

    docs
    |> Enum.map(fn {tool, op, tf} -> {tool, op, score(terms, tf, df, n, avg)} end)
    |> Enum.filter(fn {_, _, s} -> s > 0 end)
    |> Enum.sort_by(fn {tool, _, s} -> {-s, tool["name"]} end)
    |> Enum.take(limit)
    |> Enum.map(fn {tool, op, _} ->
      %{
        name: tool["name"],
        title: op.summary,
        summary: op.summary,
        risk: op.risk,
        toolset: to_string(op.toolset)
      }
    end)
  end

  defp score(terms, tf, df, n, avg) do
    len = tf |> Map.values() |> Enum.sum()

    Enum.reduce(terms, 0.0, fn t, acc ->
      case Map.get(tf, t, 0) do
        0 ->
          acc

        f ->
          acc +
            :math.log(1 + (n - df[t] + 0.5) / (df[t] + 0.5)) * f * 2.2 /
              (f + 1.2 * (0.25 + 0.75 * len / avg))
      end
    end)
  end

  defp tokens(text), do: ~r/[a-z0-9]{2,}/ |> Regex.scan(String.downcase(text)) |> List.flatten()

  @doc """
  Argument defaults from the token (07 §2.3, no server-side "current env"): `org_id` is the token's org, `env_id`
  the one environment of a token restricted to a single environment. Explicit arguments win.
  """
  @spec defaults(Op.t(), Actor.t() | nil, map()) :: map()
  def defaults(_op, nil, args), do: args

  def defaults(op, %Actor{} = actor, args) do
    props = op.input.schema().properties || %{}

    args
    |> default("org_id", Map.has_key?(props, :org_id) && actor.org_id)
    |> default("env_id", Map.has_key?(props, :env_id) && single(actor.env_ids))
  end

  defp default(args, _k, v) when v in [nil, false], do: args
  defp default(args, k, v), do: Map.put_new(args, k, v)

  defp single([id]), do: id
  defp single(_ids), do: nil

  # -- one tool ---------------------------------------------------------------------------------------------------

  defp tool(op) do
    input = input_schema(op)
    output = schema(op.output, :output)

    %{
      "name" => String.replace(op.name, ".", "_"),
      "title" => op.summary,
      "description" => description(op),
      "inputSchema" => input,
      "annotations" => %{
        "title" => op.summary,
        "readOnlyHint" => reads?(op),
        "destructiveHint" => op.risk in [:destructive, :irreversible],
        "idempotentHint" => op.idempotent or (op.risk == :read and op.name != "ket_peers.op"),
        "openWorldHint" => op.risk == :egress
      },
      "_meta" => %{
        "io.ket/op" => op.name,
        "io.ket/toolset" => to_string(op.toolset),
        "io.ket/risk" => to_string(op.risk),
        "io.ket/permission" => op.permission,
        "io.ket/core" => op.core
      }
    }
    |> put_output(output)
  end

  # MCP: an output schema describes an object
  defp put_output(tool, %{"type" => ["object", "null"]} = output),
    do: Map.put(tool, "outputSchema", Map.put(output, "type", "object"))

  defp put_output(tool, _output), do: tool

  defp input_schema(op) do
    s = schema(op.input, :input)
    drop = Enum.map(op.sensitive_inputs, &to_string/1)

    props =
      s
      |> Map.get("properties", %{})
      |> Map.drop(drop)
      |> Map.update(
        "org_id",
        nil,
        &Map.put(&1, "description", "Org id (`org_...`); defaults to the token's org")
      )
      |> Map.reject(fn {_, v} -> is_nil(v) end)
      |> confirmable(op)

    required = (Map.get(s, "required", []) -- drop) -- ["org_id"]

    s
    |> Map.put("type", "object")
    |> Map.put("properties", props)
    |> Map.put("additionalProperties", false)
    |> Map.put("required", required)
  end

  @doc "Whether every call of `op` only reads: not `ops.call` and `ket_peers.op`, whose risk is the called Op's."
  @spec reads?(Ket.Op.t()) :: boolean()
  def reads?(op), do: op.risk == :read and op.name not in ["ops.call", "ket_peers.op"]

  # 07 §4.7 path C: a call the confirmation gate may stop takes the id of the proposal a member approved
  defp confirmable(props, op) do
    if op.confirm != :never or not reads?(op),
      do:
        Map.put(props, "confirmation_id", %{
          "type" => "string",
          "description" =>
            "`prp_` id of an approved proposal: repeats a call that answered confirmation_required"
        }),
      else: props
  end

  defp description(op) do
    example =
      case op.examples do
        # string keys: atom keys of a small map encode in atom-table order, which differs per VM (prompt caches,
        # eval hashes)
        [%{input: input} | _] -> "\nExample input: " <> Jason.encode!(json(input))
        _ -> ""
      end

    String.trim("""
    #{op.summary}.

    #{String.trim(op.description)}

    Risk: #{op.risk}. Permission: #{op.permission}.#{example}
    """)
  end

  # -- OpenApiSpex (OpenAPI 3.0) → JSON Schema 2020-12 ------------------------------------------------------------

  @doc false
  # `mode` :input keeps every constraint; :output keeps only the shape (see the moduledoc)
  def schema(s, mode), do: conv(s, mode, [])

  defp conv(nil, _mode, _seen), do: %{}
  defp conv(bool, _mode, _seen) when is_boolean(bool), do: %{}
  defp conv(%OpenApiSpex.Reference{}, _mode, _seen), do: %{}

  defp conv(mod, mode, seen) when is_atom(mod) do
    if mod in seen or not (Code.ensure_loaded?(mod) and function_exported?(mod, :schema, 0)),
      do: %{},
      else: conv(mod.schema(), mode, [mod | seen])
  end

  defp conv(%Schema{} = s, mode, seen) do
    %{}
    |> put("description", s.description)
    |> put("type", type(s, mode))
    |> put(
      "properties",
      s.properties && Map.new(s.properties, fn {k, v} -> {to_string(k), conv(v, mode, seen)} end)
    )
    |> put("items", s.items && conv(s.items, mode, seen))
    |> put("additionalProperties", additional(s.additionalProperties, mode, seen))
    |> put("oneOf", s.oneOf && Enum.map(s.oneOf, &conv(&1, mode, seen)))
    |> put("anyOf", s.anyOf && Enum.map(s.anyOf, &conv(&1, mode, seen)))
    |> put("allOf", s.allOf && Enum.map(s.allOf, &conv(&1, mode, seen)))
    |> constraints(s, mode)
  end

  defp conv(%{} = map, _mode, _seen), do: json(map)
  defp conv(_other, _mode, _seen), do: %{}

  defp type(%Schema{type: nil}, _mode), do: nil

  defp type(%Schema{type: t, nullable: nullable}, mode) do
    t = if mode == :output and t == :integer, do: "number", else: to_string(t)
    if nullable == true or mode == :output, do: [t, "null"], else: t
  end

  defp additional(nil, _mode, _seen), do: nil
  defp additional(bool, :input, _seen) when is_boolean(bool), do: bool
  defp additional(bool, :output, _seen) when is_boolean(bool), do: nil
  defp additional(s, mode, seen), do: conv(s, mode, seen)

  defp constraints(map, _s, :output), do: map

  defp constraints(map, s, :input) do
    map
    |> put("required", s.required && Enum.map(s.required, &to_string/1))
    |> put("enum", s.enum && enum(s))
    |> put("format", s.format && to_string(s.format))
    |> put("pattern", js_pattern(s.pattern))
    |> put("minLength", s.minLength)
    |> put("maxLength", s.maxLength)
    |> put("minItems", s.minItems)
    |> put("maxItems", s.maxItems)
    |> put("uniqueItems", s.uniqueItems)
    |> bound("minimum", "exclusiveMinimum", s.minimum, s.exclusiveMinimum)
    |> bound("maximum", "exclusiveMaximum", s.maximum, s.exclusiveMaximum)
    |> put("default", if(s.default != nil, do: json(s.default)))
    |> put("deprecated", s.deprecated)
  end

  defp enum(s) do
    values = Enum.map(s.enum, &json/1)
    if s.nullable == true and nil not in values, do: values ++ [nil], else: values
  end

  # OpenAPI 3.0 `exclusiveMinimum: true` + `minimum: n` is 2020-12 `exclusiveMinimum: n`
  defp bound(map, _plain, _excl, nil, _), do: map
  defp bound(map, _plain, excl, v, true), do: Map.put(map, excl, v)
  defp bound(map, plain, _excl, v, _), do: Map.put(map, plain, v)

  # PCRE-only syntax (`\A`, `\z`, inline flags, possessive) is not ECMAScript: such patterns are left out
  defp js_pattern(nil), do: nil
  defp js_pattern(%Regex{source: src}), do: js_pattern(src)

  defp js_pattern(src) when is_binary(src) do
    if Regex.match?(~r/\\[AzZ]|\(\?[a-z]|\+\+|\*\+/, src), do: nil, else: src
  end

  defp put(map, _k, nil), do: map
  defp put(map, k, v), do: Map.put(map, k, v)

  @doc "A term as plain JSON data (string keys, atoms as strings), as a client receives it."
  @spec json(term()) :: term()
  def json(term), do: term |> Jason.encode!() |> Jason.decode!()
end
