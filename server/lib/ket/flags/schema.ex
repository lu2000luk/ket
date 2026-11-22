defmodule Ket.Flags.Schema do
  @moduledoc """
  `value_schema` of json flags (05 §9): a documented subset of JSON Schema 2020-12, validated by Ket itself.

  Why a subset: the only Elixir library with 2020-12 support (`jsv`) pulls in four more dependencies, and 05 §9
  names this fallback. A schema using a keyword outside the subset is refused at save, so a schema never looks
  enforced when it is not.

  Assertions: `type` (a name or a list of `null boolean object array number integer string`; `integer` = a number
  without a fraction), `enum`, `const`, `properties`, `required`, `additionalProperties` (boolean or schema),
  `items` (one schema for every element), `minItems`, `maxItems`, `uniqueItems`, `minimum`, `maximum`,
  `exclusiveMinimum`, `exclusiveMaximum` (numbers, 2020-12 form), `multipleOf`, `minLength`, `maxLength` (code
  points), `pattern` (a regex, unanchored), `minProperties`, `maxProperties`, `anyOf`, `allOf`, `oneOf`, `not`.
  Annotations (ignored): `$schema`, `$id`, `$comment`, `title`, `description`, `default`, `examples`,
  `deprecated`, `readOnly`, `writeOnly`, `format`. `true` and `false` are schemas too. Schemas nest at most 32 deep.
  """

  @types ~w(null boolean object array number integer string)
  @annotations ~w($schema $id $comment title description default examples deprecated readOnly writeOnly format)
  @keywords ~w(type enum const properties required additionalProperties items minItems maxItems uniqueItems
    minimum maximum exclusiveMinimum exclusiveMaximum multipleOf minLength maxLength pattern minProperties
    maxProperties anyOf allOf oneOf not)
  @max_depth 32

  @doc "Checks that `schema` uses only the subset, well formed. `{:error, {path, message}}` names the first problem."
  @spec check(term()) :: :ok | {:error, {String.t(), String.t()}}
  def check(schema), do: check(schema, "", 0)

  defp check(_, path, depth) when depth > @max_depth, do: {:error, {path, "nests too deep"}}
  defp check(b, _path, _depth) when is_boolean(b), do: :ok

  defp check(s, path, depth) when is_map(s) do
    case Map.keys(s) -- (@keywords ++ @annotations) do
      [] -> s |> Map.take(@keywords) |> Enum.reduce_while(:ok, &keyword(&1, &2, path, depth))
      [k | _] -> {:error, {path <> "/" <> k, "is not a supported JSON Schema keyword"}}
    end
  end

  defp check(_, path, _depth), do: {:error, {path, "must be a schema object or a boolean"}}

  @numbers ~w(minimum maximum exclusiveMinimum exclusiveMaximum)
  @counts ~w(minItems maxItems minLength maxLength minProperties maxProperties)

  defp keyword({k, v}, :ok, path, depth) do
    p = path <> "/" <> k

    case keyword_ok(k, v, p, depth) do
      :ok -> {:cont, :ok}
      {:error, {_, _}} = e -> {:halt, e}
      {:error, msg} -> {:halt, {:error, {p, msg}}}
    end
  end

  defp keyword_ok("type", v, _p, _d), do: ok(type?(v), "must be a type name or a list of them")
  defp keyword_ok("enum", v, _p, _d), do: ok(is_list(v), "must be a list")
  defp keyword_ok("const", _v, _p, _d), do: :ok

  defp keyword_ok("required", v, _p, _d),
    do: ok(is_list(v) and Enum.all?(v, &is_binary/1), "must be a list of strings")

  # value_schema patterns are written by flag authors (trusted, R-1), compiled here only to validate
  # sobelow_skip ["DOS.Regex"]
  defp keyword_ok("pattern", v, _p, _d),
    do: ok(is_binary(v) and match?({:ok, _}, Regex.compile(v)), "must be a valid regex")

  defp keyword_ok("multipleOf", v, _p, _d), do: ok(is_number(v) and v > 0, "must be a number > 0")
  defp keyword_ok("uniqueItems", v, _p, _d), do: ok(is_boolean(v), "must be a boolean")
  defp keyword_ok(k, v, _p, _d) when k in @numbers, do: ok(is_number(v), "must be a number")

  defp keyword_ok(k, v, _p, _d) when k in @counts,
    do: ok(is_integer(v) and v >= 0, "must be an integer >= 0")

  defp keyword_ok("properties", v, p, d), do: sub_map(v, p, d)
  defp keyword_ok(k, v, p, d) when k in ~w(anyOf allOf oneOf), do: sub_list(v, p, d)
  # items, additionalProperties, not
  defp keyword_ok(_k, v, p, d), do: check(v, p, d + 1)

  defp sub_map(v, p, depth) when is_map(v),
    do: Enum.reduce_while(v, :ok, fn {k, s}, :ok -> cont(check(s, p <> "/" <> k, depth + 1)) end)

  defp sub_map(_, _p, _depth), do: {:error, "must be an object of schemas"}

  defp sub_list([_ | _] = v, p, depth),
    do:
      v
      |> Enum.with_index()
      |> Enum.reduce_while(:ok, fn {s, i}, :ok -> cont(check(s, "#{p}/#{i}", depth + 1)) end)

  defp sub_list(_, _p, _depth), do: {:error, "must be a non-empty list of schemas"}

  defp cont(:ok), do: {:cont, :ok}
  defp cont(e), do: {:halt, e}

  defp type?(t) when is_binary(t), do: t in @types
  defp type?([_ | _] = ts), do: Enum.all?(ts, &(&1 in @types))
  defp type?(_), do: false

  defp ok(true, _msg), do: :ok
  defp ok(false, msg), do: {:error, msg}

  @doc """
  Validates JSON `value` against a schema that passed `check/1`. `{:error, {path, message}}`: the JSON Pointer of
  the first failing value and why.
  """
  @spec validate(term(), term()) :: :ok | {:error, {String.t(), String.t()}}
  def validate(schema, value), do: v(schema, value, "")

  defp v(true, _x, _p), do: :ok
  defp v(false, _x, p), do: {:error, {p, "no value is allowed here"}}

  defp v(s, x, p) do
    Enum.reduce_while(Map.take(s, @keywords), :ok, fn kw, :ok -> cont(rule(kw, s, x, p)) end)
  end

  defp rule({"type", t}, _s, x, p),
    do:
      fail(
        Enum.any?(List.wrap(t), &type_is?(&1, x)),
        p,
        "must be of type #{Enum.join(List.wrap(t), " or ")}"
      )

  defp rule({"enum", vs}, _s, x, p),
    do: fail(Enum.any?(vs, &equal?(&1, x)), p, "must be one of the enum values")

  defp rule({"const", c}, _s, x, p), do: fail(equal?(c, x), p, "must equal the const value")

  defp rule({"required", ks}, _s, x, p) when is_map(x) do
    case Enum.find(ks, &(not Map.has_key?(x, &1))) do
      nil -> :ok
      k -> {:error, {p, "is missing required property #{inspect(k)}"}}
    end
  end

  defp rule({"properties", props}, _s, x, p) when is_map(x),
    do:
      Enum.reduce_while(props, :ok, fn {k, sub}, :ok ->
        cont(if Map.has_key?(x, k), do: v(sub, x[k], ptr(p, k)), else: :ok)
      end)

  defp rule({"additionalProperties", sub}, s, x, p) when is_map(x) do
    known = Map.get(s, "properties", %{})

    x
    |> Enum.reject(fn {k, _} -> Map.has_key?(known, k) end)
    |> Enum.reduce_while(:ok, fn {k, val}, :ok -> cont(v(sub, val, ptr(p, k))) end)
  end

  defp rule({"minProperties", n}, _s, x, p) when is_map(x),
    do: fail(map_size(x) >= n, p, "needs at least #{n} properties")

  defp rule({"maxProperties", n}, _s, x, p) when is_map(x),
    do: fail(map_size(x) <= n, p, "allows at most #{n} properties")

  defp rule({"items", sub}, _s, x, p) when is_list(x),
    do:
      x
      |> Enum.with_index()
      |> Enum.reduce_while(:ok, fn {e, i}, :ok -> cont(v(sub, e, "#{p}/#{i}")) end)

  defp rule({"minItems", n}, _s, x, p) when is_list(x),
    do: fail(length(x) >= n, p, "needs at least #{n} items")

  defp rule({"maxItems", n}, _s, x, p) when is_list(x),
    do: fail(length(x) <= n, p, "allows at most #{n} items")

  defp rule({"uniqueItems", true}, _s, x, p) when is_list(x),
    do: fail(length(Enum.uniq_by(x, &norm/1)) == length(x), p, "items must be unique")

  defp rule({"minimum", m}, _s, x, p) when is_number(x), do: fail(x >= m, p, "must be >= #{m}")
  defp rule({"maximum", m}, _s, x, p) when is_number(x), do: fail(x <= m, p, "must be <= #{m}")

  defp rule({"exclusiveMinimum", m}, _s, x, p) when is_number(x),
    do: fail(x > m, p, "must be > #{m}")

  defp rule({"exclusiveMaximum", m}, _s, x, p) when is_number(x),
    do: fail(x < m, p, "must be < #{m}")

  defp rule({"multipleOf", m}, _s, x, p) when is_number(x) do
    q = x / m
    fail(abs(q - Float.round(q)) < 1.0e-9, p, "must be a multiple of #{m}")
  end

  defp rule({"minLength", n}, _s, x, p) when is_binary(x),
    do: fail(String.length(x) >= n, p, "must be at least #{n} characters")

  defp rule({"maxLength", n}, _s, x, p) when is_binary(x),
    do: fail(String.length(x) <= n, p, "must be at most #{n} characters")

  # pattern of a saved value_schema (trusted flag author); the subject is an author-written variant value
  # sobelow_skip ["DOS.Regex"]
  defp rule({"pattern", re}, _s, x, p) when is_binary(x),
    do: fail(Regex.match?(Regex.compile!(re), x), p, "must match #{re}")

  defp rule({"allOf", subs}, _s, x, p),
    do: Enum.reduce_while(subs, :ok, fn sub, :ok -> cont(v(sub, x, p)) end)

  defp rule({"anyOf", subs}, _s, x, p),
    do: fail(Enum.any?(subs, &(v(&1, x, p) == :ok)), p, "must match at least one anyOf schema")

  defp rule({"oneOf", subs}, _s, x, p),
    do:
      fail(Enum.count(subs, &(v(&1, x, p) == :ok)) == 1, p, "must match exactly one oneOf schema")

  defp rule({"not", sub}, _s, x, p),
    do: fail(v(sub, x, p) != :ok, p, "must not match the not schema")

  # a keyword about another type does not apply
  defp rule(_kw, _s, _x, _p), do: :ok

  defp type_is?("null", x), do: x == nil
  defp type_is?("boolean", x), do: is_boolean(x)
  defp type_is?("object", x), do: is_map(x)
  defp type_is?("array", x), do: is_list(x)
  defp type_is?("number", x), do: is_number(x)
  defp type_is?("integer", x), do: is_integer(x) or (is_float(x) and x == trunc(x))
  defp type_is?("string", x), do: is_binary(x)

  # JSON equality: 1 == 1.0
  defp equal?(a, b), do: norm(a) == norm(b)

  defp norm(f) when is_float(f) and f == trunc(f), do: trunc(f)
  defp norm(m) when is_map(m), do: Map.new(m, fn {k, v} -> {k, norm(v)} end)
  defp norm(l) when is_list(l), do: Enum.map(l, &norm/1)
  defp norm(x), do: x

  defp ptr(p, k), do: p <> "/" <> (k |> String.replace("~", "~0") |> String.replace("/", "~1"))

  defp fail(true, _p, _msg), do: :ok
  defp fail(false, p, msg), do: {:error, {p, msg}}
end
