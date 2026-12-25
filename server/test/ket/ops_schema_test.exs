defmodule Ket.OpsSchemaTest do
  # Every registered Op documents itself consistently (01 §9.3): example inputs cast, example outputs match the
  # declared output schema strictly (no keys the schema does not name), path params are input fields.
  use ExUnit.Case, async: true

  alias OpenApiSpex.Schema

  @ops Ket.Ops.all()

  test "every Op has an example with an output" do
    missing = for op <- @ops, not Enum.any?(op.examples, &Map.has_key?(&1, :output)), do: op.name
    assert missing == []
  end

  test "example inputs cast against the input schema" do
    bad =
      for op <- @ops,
          ex <- op.examples,
          match?({:error, _}, OpenApiSpex.cast_value(ex.input, op.input.schema())),
          do: op.name

    assert bad == []
  end

  test "example outputs match the output schema strictly" do
    bad =
      for op <- @ops,
          %{output: out} <- op.examples,
          errors = check(out, op.output, "#"),
          errors != [],
          do: {op.name, errors}

    assert bad == []
  end

  test "http path params are input properties" do
    bad =
      for op <- @ops,
          {_method, path} = op.http,
          ":" <> param <- String.split(path, "/"),
          not Map.has_key?(op.input.schema().properties, String.to_atom(param)),
          do: {op.name, param}

    assert bad == []
  end

  # loads every module: slow on a cold, busy machine
  @tag timeout: 300_000
  test "schema module titles are unique (OpenAPI component names)" do
    titles =
      @ops
      |> Enum.flat_map(&[&1.input, &1.output])
      |> Enum.reduce(%{}, &modules/2)
      |> Enum.group_by(fn {_mod, title} -> title end, fn {mod, _} -> mod end)
      |> Enum.filter(fn {_t, mods} -> length(mods) > 1 end)

    assert titles == []
  end

  test "the validator rejects a list where an object is declared" do
    assert check(%{cohorts: []}, Ket.Ops.Cohorts.Cohort, "#") == ["#: unknown key cohorts"]
    assert check([%{}], Ket.Ops.Cohorts.Cohort, "#") == ["#: expected object"]
    assert check(%{kind: "nope"}, Ket.Ops.Cohorts.Cohort, "#/") |> length() == 1
  end

  # --- a strict structural validator over OpenApiSpex schemas --------------------------------------------------

  defp check(value, schema, path) when is_atom(schema) and not is_nil(schema),
    do: check(value, schema.schema(), path)

  defp check(_value, nil, _path), do: []

  defp check(nil, %Schema{} = s, path),
    do: if(s.nullable == true or is_nil(s.type), do: [], else: ["#{path}: null"])

  defp check(value, %Schema{oneOf: [_ | _] = alts}, path), do: any_of(value, alts, path)
  defp check(value, %Schema{anyOf: [_ | _] = alts}, path), do: any_of(value, alts, path)

  defp check(value, %Schema{enum: [_ | _] = enum}, path) do
    # a map can meet an enum alternative of a oneOf (e.g. on_client_abort "cancel" | {when})
    if not is_map(value) and to_string(value) in Enum.map(enum, &to_string/1),
      do: [],
      else: ["#{path}: #{inspect(value)} not in enum"]
  end

  defp check(value, %Schema{type: :object} = s, path) when is_map(value) do
    props = s.properties || %{}
    known = Map.new(props, fn {k, v} -> {to_string(k), v} end)

    missing =
      for r <- s.required || [],
          not Map.has_key?(value, r) and not Map.has_key?(value, to_string(r)),
          do: "#{path}: missing #{r}"

    missing ++
      Enum.flat_map(value, fn {k, v} ->
        key = to_string(k)

        check_key(
          v,
          Map.fetch(known, key),
          s.additionalProperties,
          props != %{},
          "#{path}/#{key}"
        )
      end)
  end

  defp check(value, %Schema{type: :array, items: items}, path) when is_list(value),
    do:
      value
      |> Enum.with_index()
      |> Enum.flat_map(fn {v, i} -> check(v, items, "#{path}/#{i}") end)

  defp check(value, %Schema{type: type}, path) do
    ok =
      case type do
        nil -> true
        :string -> is_binary(value)
        :integer -> is_integer(value)
        :number -> is_number(value)
        :boolean -> is_boolean(value)
        _ -> false
      end

    if ok, do: [], else: ["#{path}: expected #{type}"]
  end

  defp check_key(v, {:ok, sub}, _extra, _props?, path), do: check(v, sub, path)

  defp check_key(_v, :error, extra, true, path) when extra in [nil, false],
    do: [String.replace(path, ~r{/([^/]*)\z}, ": unknown key \\1")]

  defp check_key(v, :error, %Schema{} = extra, _props?, path), do: check(v, extra, path)

  defp check_key(v, :error, extra, _props?, path)
       when is_atom(extra) and extra not in [nil, true, false],
       do: check(v, extra, path)

  defp check_key(_v, _found, _extra, _props?, _path), do: []

  defp any_of(value, alts, path) do
    if Enum.any?(alts, &(check(value, &1, path) == [])),
      do: [],
      else: ["#{path}: matches none of the alternatives"]
  end

  # every schema module reachable from `schema`, as {module, title}
  defp modules(mod, acc) when is_atom(mod) and not is_nil(mod) and mod not in [true, false] do
    if Map.has_key?(acc, mod),
      do: acc,
      else: modules(mod.schema(), Map.put(acc, mod, mod.schema().title))
  end

  defp modules(%Schema{} = s, acc) do
    subs =
      Map.values(s.properties || %{}) ++
        [s.items, s.additionalProperties] ++ (s.oneOf || []) ++ (s.anyOf || []) ++ (s.allOf || [])

    Enum.reduce(subs, acc, &modules/2)
  end

  defp modules(_other, acc), do: acc
end
