defmodule Ket.Ops.ScriptTypes.TsSchema do
  @moduledoc """
  TypeScript types of an Op's JSON Schemas (`Ket.Ops.Catalog.schema/2`) for `ket types` (21 §10): the cached Ops of a
  Ket peer. Names and enum values come from another instance, so each is printed as a JSON string literal; nothing
  else of a schema (descriptions above all) reaches the file.

  An input keeps its `required` fields, except the ids the bridge fills in (`env_id`, `project_id`, `org_id`). The
  schemas of outputs call everything nullable and nothing required: a property prints as `"k"?: T | null`, an item
  or map value as `T`. What a schema does not say, and what is nested deeper than 6 levels, is `Ket.JsonValue`.
  """
  @filled ~w(env_id project_id org_id)
  @depth 6
  @any "Ket.JsonValue"

  @doc "The type of a schema: `:input` or `:output`."
  @spec type(term(), :input | :output) :: String.t()
  def type(schema, mode), do: ts(schema, mode, @depth)

  defp ts(_schema, _mode, 0), do: @any
  defp ts(%{"enum" => [_ | _] = values}, _mode, _d), do: union(Enum.map(values, &literal/1))

  defp ts(%{"type" => types} = s, mode, d) when is_list(types) do
    # an output is always "or null": said once, by its property
    types = if mode == :output, do: types -- ["null"], else: types
    types |> Enum.map(&ts(%{s | "type" => &1}, mode, d)) |> union()
  end

  defp ts(%{"type" => "string"}, _mode, _d), do: "string"
  defp ts(%{"type" => t}, _mode, _d) when t in ["number", "integer"], do: "number"
  defp ts(%{"type" => "boolean"}, _mode, _d), do: "boolean"
  defp ts(%{"type" => "null"}, _mode, _d), do: "null"

  defp ts(%{"type" => "array"} = s, mode, d),
    do: "ReadonlyArray<" <> ts(s["items"], mode, d - 1) <> ">"

  defp ts(%{"properties" => %{} = props} = s, mode, d) when props != %{} do
    required = if mode == :input, do: List.wrap(s["required"]) -- @filled, else: []

    fields =
      props
      |> Enum.sort()
      |> Enum.map_join("; ", fn {k, v} ->
        # an open value has null already
        t = ts(v, mode, d - 1)
        t = if mode == :output and t != @any, do: t <> " | null", else: t
        "#{literal(k)}#{if k in required, do: "", else: "?"}: #{t}"
      end)

    "{ #{fields} }" <> if(open?(s, mode), do: " & Ket.JsonObject", else: "")
  end

  defp ts(%{"additionalProperties" => %{} = values}, mode, d) when values != %{},
    do: "{ [key: string]: #{ts(values, mode, d - 1)} }"

  defp ts(%{"type" => "object"}, _mode, _d), do: "Ket.JsonObject"

  defp ts(%{} = s, mode, d) do
    case s["oneOf"] || s["anyOf"] do
      [_ | _] = any -> any |> Enum.map(&ts(&1, mode, d - 1)) |> union()
      _ -> @any
    end
  end

  defp ts(_schema, _mode, _d), do: @any

  # an open input object takes more than its schema lists; an output prints what it lists
  defp open?(s, mode), do: mode == :input and s["additionalProperties"] not in [nil, false]

  defp union(types) do
    types = Enum.uniq(types)
    if types == [] or @any in types, do: @any, else: Enum.join(types, " | ")
  end

  defp literal(v), do: Jason.encode!(v)
end
