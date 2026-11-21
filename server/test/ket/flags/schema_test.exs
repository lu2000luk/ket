defmodule Ket.Flags.SchemaTest do
  # 05 §9: the value_schema subset of json flags
  use ExUnit.Case, async: true

  alias Ket.Flags.Schema

  @schema %{
    "$schema" => "https://json-schema.org/draft/2020-12/schema",
    "title" => "checkout",
    "type" => "object",
    "required" => ["limit"],
    "properties" => %{
      "limit" => %{"type" => "integer", "minimum" => 1, "maximum" => 10},
      "theme" => %{"enum" => ["dark", "light"]},
      "tags" => %{
        "type" => "array",
        "items" => %{"type" => "string", "pattern" => "^[a-z]+$"},
        "uniqueItems" => true
      },
      "ratio" => %{"type" => ["number", "null"], "exclusiveMaximum" => 1, "multipleOf" => 0.25}
    },
    "additionalProperties" => false
  }

  test "check: the subset is accepted, anything else is refused with its pointer" do
    assert Schema.check(@schema) == :ok
    assert Schema.check(true) == :ok

    assert Schema.check(%{"anyOf" => [%{"type" => "string"}, %{"const" => 1}], "not" => false}) ==
             :ok

    assert {:error, {"/$ref", _}} = Schema.check(%{"$ref" => "#/x"})

    assert {:error, {"/properties/a/type", _}} =
             Schema.check(%{"properties" => %{"a" => %{"type" => "date"}}})

    assert {:error, {"/pattern", _}} = Schema.check(%{"pattern" => "("})
    assert {:error, {"/minItems", _}} = Schema.check(%{"minItems" => -1})
    assert {:error, {"/anyOf", _}} = Schema.check(%{"anyOf" => []})
    assert {:error, {"", _}} = Schema.check([1])
    deep = Enum.reduce(1..40, true, fn _, s -> %{"items" => s} end)
    assert {:error, {_, "nests too deep"}} = Schema.check(deep)
  end

  test "validate: each assertion, with the failing value's JSON pointer" do
    ok = %{"limit" => 3, "theme" => "dark", "tags" => ["a", "b"], "ratio" => 0.5}
    assert Schema.validate(@schema, ok) == :ok
    assert Schema.validate(@schema, %{"limit" => 3.0, "ratio" => nil}) == :ok

    for {value, ptr} <- [
          {%{"theme" => "dark"}, ""},
          {%{"limit" => 0}, "/limit"},
          {%{"limit" => 2.5}, "/limit"},
          {%{"limit" => 1, "theme" => "blue"}, "/theme"},
          {%{"limit" => 1, "tags" => ["A"]}, "/tags/0"},
          {%{"limit" => 1, "tags" => ["a", "a"]}, "/tags"},
          {%{"limit" => 1, "ratio" => 1}, "/ratio"},
          {%{"limit" => 1, "ratio" => 0.3}, "/ratio"},
          {%{"limit" => 1, "extra" => 1}, "/extra"},
          {"text", ""}
        ] do
      assert {:error, {^ptr, _}} = Schema.validate(@schema, value), inspect(value)
    end

    assert {:error, _} = Schema.validate(false, 1)
    assert :ok = Schema.validate(%{"oneOf" => [%{"type" => "string"}, %{"type" => "integer"}]}, 1)

    assert {:error, _} =
             Schema.validate(%{"oneOf" => [%{"type" => "number"}, %{"type" => "integer"}]}, 1)

    assert {:error, _} = Schema.validate(%{"not" => %{"type" => "string"}}, "x")
    assert :ok = Schema.validate(%{"minLength" => 2, "maxLength" => 2}, "é!")
  end
end
