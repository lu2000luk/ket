defmodule Ket.Ops.TsSchemaTest do
  # The types of a peer's Ops (21 §10, #413). The golden file is what `ket types` writes for real Op schemas;
  # packages/script-types/test/types.test.ts type-checks a sample script against it. Regenerate it with
  # `KET_GOLDEN=1 mix test test/ket/ops/ts_schema_test.exs`.
  use ExUnit.Case, async: true

  alias Ket.Ops
  alias Ket.Ops.Catalog
  alias Ket.Ops.ScriptTypes.{Generate, TsSchema}

  @golden Path.expand("../../../../packages/script-types/test/env/ket-peers.d.ts", __DIR__)
  @ops ~w(computed.set flags.evaluate flags.get flags.list users.get)

  test "inputs keep what is required, outputs are optional and nullable, unknown is JsonValue" do
    input = %{
      "type" => "object",
      "properties" => %{
        "env_id" => %{"type" => "string"},
        "key" => %{"type" => "string", "description" => "*/ x"},
        "mode" => %{"type" => "string", "enum" => ["a", "b\""]},
        "tags" => %{"type" => "array", "items" => %{"type" => ["integer", "null"]}},
        "any" => %{}
      },
      "required" => ["env_id", "key"],
      "additionalProperties" => false
    }

    assert TsSchema.type(input, :input) ==
             ~S({ "any"?: Ket.JsonValue; "env_id"?: string; "key": string; "mode"?: "a" | "b\""; "tags"?: ReadonlyArray<number | null> })

    assert TsSchema.type(%{input | "additionalProperties" => true}, :input) =~
             "} & Ket.JsonObject"

    output = %{
      "type" => ["object", "null"],
      "properties" => %{
        "n" => %{"type" => ["number", "null"]},
        "rows" => %{"type" => ["array", "null"], "items" => %{"type" => ["string", "null"]}},
        "map" => %{
          "type" => ["object", "null"],
          "additionalProperties" => %{"type" => ["boolean", "null"]}
        }
      }
    }

    assert TsSchema.type(output, :output) ==
             ~S({ "map"?: { [key: string]: boolean } | null; "n"?: number | null; "rows"?: ReadonlyArray<string> | null })

    either = %{"oneOf" => [%{"type" => "string"}, %{"type" => "number"}]}
    assert TsSchema.type(either, :input) == "string | number"

    for open <- [nil, %{}, %{"oneOf" => [%{}, %{"type" => "string"}]}],
        do: assert(TsSchema.type(open, :input) == "Ket.JsonValue")

    deep =
      Enum.reduce(1..20, %{"type" => "string"}, &%{"type" => "array", "items" => &2, "n" => &1})

    assert TsSchema.type(deep, :input) =~ "Ket.JsonValue"
  end

  test "the golden file is what real Ops give" do
    ops =
      Enum.map_join(@ops, "; ", fn name ->
        {:ok, op} = Ops.fetch(name)
        json = &(&1 |> Jason.encode!() |> Jason.decode!())
        input = op.input |> Catalog.schema(:input) |> json.() |> TsSchema.type(:input)
        output = op.output |> Catalog.schema(:output) |> json.() |> TsSchema.type(:output)
        "#{inspect(name)}: { input: #{input}; output: #{output} }"
      end)

    text = Generate.render([{"ketPeers", {:object, [{"partner", "{ ops: { #{ops} } }"}]}}])

    if System.get_env("KET_GOLDEN") do
      File.mkdir_p!(Path.dirname(@golden))
      File.write!(@golden, text)
    end

    assert String.replace(File.read!(@golden), "\r\n", "\n") == text
  end
end
