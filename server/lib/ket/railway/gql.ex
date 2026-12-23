defmodule Ket.Railway.GQL do
  @moduledoc """
  The Railway GraphQL query builder and schema guard (27 §25). A query is data, never pasted text:

      %{op: :query, name: "KetProject", vars: [{"id", "String!"}],
        select: [{"project", [id: {:var, "id"}], ["id", "name"]}]}

  A selection is a field name (a leaf), `{field, args, selections}` or an inline fragment `{:on, type, selections}`
  (a union member, e.g. RailQL's results; `__typename` is a leaf of every object, interface and union); args are
  `{name, value}` pairs whose value
  is `{:var, name}`, an enum literal (an upper-case atom), an integer, a boolean, a list or an input object (a
  keyword list or map). String literals are refused: every value that may come from a caller travels in the
  variables, so no input ever becomes query text.

  `validate/2` checks a query against the checked-in trimmed introspection snapshot `priv/railway/schema.json`
  (`scripts/railway-schema.mjs` writes it): fields and arguments exist, required arguments are given, variable,
  enum and input object values fit their types, objects have selections and leaves none, every variable is
  declared and used. `fingerprint/2` hashes the signatures of exactly the fields, arguments, input fields and enum
  values Ket's queries use; the install health check compares the hash of the live API (`fingerprint_query/1`,
  `from_introspection/1`) with the snapshot's, so a drift degrades the install instead of breaking a stream later.
  """

  @path "priv/railway/schema.json"
  @external_resource Path.join([__DIR__, "../../..", @path])
  @roots %{query: "Query", mutation: "Mutation", subscription: "Subscription"}
  @ident ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/
  @enum ~r/\A[A-Z][A-Z0-9_]*\z/

  @type value ::
          {:var, String.t()} | atom() | integer() | boolean() | [value()] | map() | keyword()
  @type selection :: String.t() | {String.t(), [{atom() | String.t(), value()}], [selection()]}
  @type t :: %{
          required(:op) => :query | :mutation | :subscription,
          required(:name) => String.t(),
          required(:select) => [selection()],
          optional(:vars) => [{String.t(), String.t()}]
        }

  @doc "The snapshot (`types` map of compact types) from `priv/railway/schema.json`, read once per node."
  @spec schema() :: map()
  # the path is the fixed priv snapshot, never caller input
  # sobelow_skip ["Traversal.FileModule"]
  def schema do
    case :persistent_term.get({__MODULE__, :schema}, nil) do
      nil ->
        s = :ket |> Application.app_dir(@path) |> File.read!() |> Jason.decode!()
        :persistent_term.put({__MODULE__, :schema}, s)
        s

      s ->
        s
    end
  end

  # --- text ----------------------------------------------------------------------------------------------------------

  @doc "The GraphQL document of query `q` (an `ArgumentError` for a string literal or a bad name)."
  @spec text(t()) :: String.t()
  def text(%{op: op, name: name, select: select} = q) do
    ident!(name)

    vars =
      case Map.get(q, :vars, []) do
        [] -> ""
        vs -> "(" <> Enum.map_join(vs, ", ", fn {n, t} -> "$#{ident!(n)}: #{type!(t)}" end) <> ")"
      end

    "#{op} #{name}#{vars} " <> selection_set(select)
  end

  defp selection_set(select), do: "{ " <> Enum.map_join(select, " ", &field_text/1) <> " }"

  defp field_text(name) when is_binary(name), do: ident!(name)
  defp field_text({:on, type, sub}), do: "... on " <> ident!(type) <> " " <> selection_set(sub)

  defp field_text({name, args, sub}) do
    args =
      case args do
        [] -> ""
        _ -> "(" <> Enum.map_join(args, ", ", fn {k, v} -> "#{ident!(k)}: #{value(v)}" end) <> ")"
      end

    ident!(name) <> args <> if(sub == [], do: "", else: " " <> selection_set(sub))
  end

  defp value({:var, n}), do: "$" <> ident!(n)
  defp value(b) when is_boolean(b), do: to_string(b)
  defp value(i) when is_integer(i), do: Integer.to_string(i)
  defp value(nil), do: "null"
  defp value(a) when is_atom(a), do: enum!(a)
  defp value(l) when is_list(l) and l != [] and is_tuple(hd(l)), do: object(l)
  defp value(l) when is_list(l), do: "[" <> Enum.map_join(l, ", ", &value/1) <> "]"
  defp value(m) when is_map(m), do: object(Enum.sort(Map.to_list(m)))

  defp value(other),
    do: raise(ArgumentError, "GraphQL literal #{inspect(other)}: pass it as a variable")

  defp object(kv),
    do: "{" <> Enum.map_join(kv, ", ", fn {k, v} -> "#{ident!(k)}: #{value(v)}" end) <> "}"

  defp ident!(n) do
    n = to_string(n)
    if n =~ @ident, do: n, else: raise(ArgumentError, "bad GraphQL name #{inspect(n)}")
  end

  defp enum!(a) do
    s = Atom.to_string(a)
    if s =~ @enum, do: s, else: raise(ArgumentError, "bad GraphQL enum #{inspect(a)}")
  end

  defp type!(t) do
    if t =~ ~r/\A\[?[A-Za-z_][A-Za-z0-9_]*!?\]?!?\z/,
      do: t,
      else: raise(ArgumentError, "bad GraphQL type #{inspect(t)}")
  end

  # --- validation ----------------------------------------------------------------------------------------------------

  @doc "`:ok` when `q` fits the schema (default: the snapshot), else `{:error, [message]}`."
  @spec validate(t(), map()) :: :ok | {:error, [String.t()]}
  def validate(q, schema \\ schema()) do
    case walk(q, schema) do
      {[], _lines} -> :ok
      {errors, _lines} -> {:error, Enum.reverse(errors)}
    end
  end

  @doc """
  The schema fingerprint of `queries` in `schema` (default: the snapshot): a SHA-256 over the sorted signature
  lines of every field, argument, input field and enum value they use (`lines/2`), hex.
  """
  @spec fingerprint([t()], map()) :: String.t()
  def fingerprint(queries, schema \\ schema()) do
    :crypto.hash(:sha256, Enum.join(lines(queries, schema), "\n")) |> Base.encode16(case: :lower)
  end

  @doc "The sorted signature lines `fingerprint/2` hashes; a field the schema lacks reads `Type.field:MISSING`."
  @spec lines([t()], map()) :: [String.t()]
  def lines(queries, schema \\ schema()) do
    queries |> Enum.flat_map(&elem(walk(&1, schema), 1)) |> Enum.uniq() |> Enum.sort()
  end

  @doc "The type names the signature lines of `queries` read (what the live check introspects)."
  @spec used_types([t()]) :: [String.t()]
  def used_types(queries) do
    queries
    |> lines()
    |> Enum.map(&(&1 |> String.split(["."], parts: 2) |> hd() |> String.split("=") |> hd()))
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc "An introspection document asking for `types` (aliases `t0`, `t1`, …), in the shape `from_introspection/1` reads."
  @spec fingerprint_query([String.t()]) :: String.t()
  def fingerprint_query(types) do
    aliases =
      types
      |> Enum.with_index()
      |> Enum.map_join(" ", fn {t, i} ->
        ~s|t#{i}: __type(name: "#{ident!(t)}") { name kind fields(includeDeprecated: true) { name args { name type { ...R } } type { ...R } } inputFields { name type { ...R } } enumValues(includeDeprecated: true) { name } }|
      end)

    "query KetSchemaFingerprint { #{aliases} } " <>
      "fragment R on __Type { kind name ofType { kind name ofType { kind name ofType { kind name ofType { kind name } } } } }"
  end

  @doc "The compact schema (`%{\"types\" => …}`, the snapshot's shape) of an introspection answer's `__type` values."
  @spec from_introspection([map() | nil]) :: map()
  def from_introspection(types) do
    compact =
      for %{"name" => name} = t <- types, into: %{} do
        {name,
         %{"kind" => t["kind"]}
         |> put_some("fields", t["fields"], fn fs ->
           Map.new(fs, fn f ->
             {f["name"],
              %{
                "type" => ref(f["type"]),
                "args" => Map.new(f["args"], &{&1["name"], ref(&1["type"])})
              }}
           end)
         end)
         |> put_some("inputFields", t["inputFields"], fn fs ->
           Map.new(fs, &{&1["name"], ref(&1["type"])})
         end)
         |> put_some("enumValues", t["enumValues"], fn vs -> Enum.map(vs, & &1["name"]) end)}
      end

    %{"types" => compact}
  end

  defp put_some(map, _key, nil, _fun), do: map
  defp put_some(map, key, v, fun), do: Map.put(map, key, fun.(v))

  defp ref(%{"kind" => "NON_NULL", "ofType" => t}), do: ref(t) <> "!"
  defp ref(%{"kind" => "LIST", "ofType" => t}), do: "[" <> ref(t) <> "]"
  defp ref(%{"name" => n}), do: n

  # {errors, signature lines}
  defp walk(%{op: op, select: select} = q, schema) do
    types = schema["types"]
    vars = Map.new(Map.get(q, :vars, []))
    acc = %{errors: [], lines: [], used: MapSet.new(), types: types, vars: vars}

    acc =
      Enum.reduce(vars, acc, fn {n, t}, acc ->
        if Map.has_key?(types, base(t)), do: acc, else: err(acc, "$#{n}: unknown type #{t}")
      end)

    acc = select(acc, Map.fetch!(@roots, op), select)

    acc =
      Enum.reduce(Map.keys(vars), acc, fn n, acc ->
        if MapSet.member?(acc.used, n), do: acc, else: err(acc, "$#{n} is declared but not used")
      end)

    {acc.errors, acc.lines}
  end

  defp select(acc, type, selections), do: Enum.reduce(selections, acc, &field(&2, type, &1))

  defp field(acc, _type, "__typename"), do: acc
  defp field(acc, type, name) when is_binary(name), do: field(acc, type, {name, [], []})

  # an inline fragment: the member must be an object of the snapshot and, when the snapshot lists the union's
  # possibleTypes, one of them; its line puts the union among the types the live check introspects
  defp field(acc, type, {:on, member, sub}) do
    possible = get_in(acc.types, [type, "possibleTypes"])
    acc = line(acc, "#{type}.... on #{member}")

    cond do
      get_in(acc.types, [member, "kind"]) != "OBJECT" ->
        err(acc, "... on #{member}: not an object of the snapshot")

      is_list(possible) and member not in possible ->
        err(acc, "... on #{member}: not a member of #{type}")

      true ->
        select(acc, member, sub)
    end
  end

  defp field(acc, type, {name, args, sub}) do
    args = Enum.map(args, fn {k, v} -> {to_string(k), v} end)

    case get_in(acc.types, [type, "fields", name]) do
      nil ->
        acc |> line("#{type}.#{name}:MISSING") |> err("#{type}.#{name} does not exist")

      %{"type" => ret, "args" => decl} ->
        sig = Enum.map_join(Enum.sort(args), ",", fn {k, _} -> "#{k}:#{decl[k] || "MISSING"}" end)

        acc
        |> line("#{type}.#{name}(#{sig}):#{ret}")
        |> check_args(type, name, args, decl)
        |> check_sub(type, name, base(ret), sub)
    end
  end

  defp check_args(acc, type, name, args, decl) do
    acc =
      Enum.reduce(args, acc, fn {k, v}, acc ->
        case decl[k] do
          nil -> err(acc, "#{type}.#{name}: no argument #{k}")
          t -> check_value(acc, "#{type}.#{name}(#{k})", t, v)
        end
      end)

    Enum.reduce(decl, acc, fn {k, t}, acc ->
      if String.ends_with?(t, "!") and not List.keymember?(args, k, 0),
        do: err(acc, "#{type}.#{name}: argument #{k} is required"),
        else: acc
    end)
  end

  defp check_sub(acc, type, name, ret, sub) do
    case get_in(acc.types, [ret, "kind"]) do
      kind when kind in ["OBJECT", "INTERFACE", "UNION"] and sub == [] ->
        err(acc, "#{type}.#{name}: #{ret} needs a selection")

      kind when kind in ["OBJECT", "INTERFACE", "UNION"] ->
        select(acc, ret, sub)

      nil when sub != [] ->
        err(acc, "#{type}.#{name}: #{ret} is not in the snapshot")

      _ when sub != [] ->
        err(acc, "#{type}.#{name}: #{ret} is a leaf")

      _ ->
        acc
    end
  end

  defp check_value(acc, at, type, {:var, n}) do
    acc = %{acc | used: MapSet.put(acc.used, n)}

    case acc.vars[n] do
      nil -> err(acc, "#{at}: $#{n} is not declared")
      vt -> if fits?(vt, type), do: acc, else: err(acc, "#{at}: $#{n} is #{vt}, needs #{type}")
    end
  end

  defp check_value(acc, at, type, nil) do
    if String.ends_with?(type, "!"), do: err(acc, "#{at}: null for #{type}"), else: acc
  end

  defp check_value(acc, at, type, v) do
    inner = String.trim_trailing(type, "!")

    cond do
      String.starts_with?(inner, "[") and is_list(v) and not keyword?(v) ->
        elem_type = inner |> String.trim_leading("[") |> String.trim_trailing("]")
        Enum.reduce(v, acc, &check_value(&2, at, elem_type, &1))

      is_map(v) or keyword?(v) ->
        check_object(acc, at, inner, v)

      true ->
        check_scalar(acc, at, inner, v)
    end
  end

  defp check_object(acc, at, type, v) do
    case acc.types[type] do
      %{"kind" => "INPUT_OBJECT", "inputFields" => fields} ->
        Enum.reduce(v, acc, fn {k, fv}, acc -> check_input_field(acc, at, type, fields, k, fv) end)

      _ ->
        err(acc, "#{at}: #{type} is not an input object")
    end
  end

  defp check_input_field(acc, at, type, fields, k, fv) do
    k = to_string(k)

    case fields[k] do
      nil -> err(acc, "#{at}: #{type} has no field #{k}")
      ft -> acc |> line("#{type}.#{k}:#{ft}") |> check_value("#{at}.#{k}", ft, fv)
    end
  end

  defp check_scalar(acc, at, type, v) when is_atom(v) and not is_boolean(v) do
    value = Atom.to_string(v)

    case acc.types[type] do
      %{"kind" => "ENUM", "enumValues" => values} ->
        if value in values,
          do: line(acc, "#{type}=#{value}"),
          else:
            acc |> line("#{type}=#{value}:MISSING") |> err("#{at}: #{type} has no value #{value}")

      _ ->
        err(acc, "#{at}: #{type} is not an enum")
    end
  end

  defp check_scalar(acc, at, type, v) do
    ok? =
      case type do
        "Int" -> is_integer(v)
        "Float" -> is_number(v)
        "Boolean" -> is_boolean(v)
        # Cloudflare's scalar (Ket.Cloudflare.Queries)
        "uint64" -> is_integer(v) and v >= 0
        _ -> false
      end

    if ok?, do: acc, else: err(acc, "#{at}: #{inspect(v)} is not a #{type}")
  end

  # a variable of a non-null type fits a nullable argument of the same type
  defp fits?(var_type, arg_type),
    do: strip(var_type) == strip(arg_type) and nullable_ok?(var_type, arg_type)

  defp nullable_ok?(var_type, arg_type),
    do: not String.ends_with?(arg_type, "!") or String.ends_with?(var_type, "!")

  defp strip(t), do: String.replace(t, "!", "")

  defp keyword?([{k, _} | _]) when is_atom(k) or is_binary(k), do: true
  defp keyword?(_), do: false

  defp base(t), do: String.replace(t, ~r/[\[\]!]/, "")

  defp err(acc, msg), do: %{acc | errors: [msg | acc.errors]}
  defp line(acc, l), do: %{acc | lines: [l | acc.lines]}
end
