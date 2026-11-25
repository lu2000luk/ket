defmodule Ket.Ops.DocCoverageTest do
  # 08 §3.1: every Op documents a summary, a description, at least one request and response example and its error
  # codes, in the Op and in the OpenAPI document (which the REST reference, @ket/api, MCP and the agent read).
  use ExUnit.Case, async: true

  setup_all do
    json =
      KetWeb.ApiSpec.spec()
      |> OpenApiSpex.OpenApi.to_map(vendor_extensions: true)
      |> Jason.encode!()
      |> Jason.decode!()

    %{json: json}
  end

  defp operation(json, op) do
    {method, path} = op.http
    get_in(json, ["paths", Regex.replace(~r/:(\w+)/, path, "{\\1}"), to_string(method)])
  end

  test "every Op has a summary, a description of at most 1200 chars and an input+output example" do
    for op <- Ket.Ops.all() do
      assert String.trim(op.summary) != "", op.name
      assert String.trim(op.description) != "" and String.length(op.description) <= 1200, op.name

      assert Enum.any?(op.examples, &(Map.has_key?(&1, :input) and Map.has_key?(&1, :output))),
             "#{op.name}: needs an example with input and output"
    end
  end

  test "every operation documents its examples and error codes", %{json: json} do
    codes = Ket.Error.codes() |> Map.keys() |> Enum.map(&Atom.to_string/1)

    for op <- Ket.Ops.all() do
      o = operation(json, op)

      assert [_ | _] = o["x-ket-examples"], op.name
      assert [_ | _] = errors = o["x-ket-errors"], op.name

      assert errors -- codes == [],
             "#{op.name}: unregistered error codes #{inspect(errors -- codes)}"

      assert "forbidden" in errors and "invalid_input" in errors, op.name

      media = o["responses"]["200"]["content"] |> Map.values() |> hd()
      assert map_size(media["examples"] || %{}) >= 1, "#{op.name}: no response example"
      assert o["responses"]["default"], op.name
    end
  end

  test "the error codes follow the Op metadata", %{json: json} do
    {:ok, create} = Ket.Ops.fetch("keys.create")
    errors = operation(json, create)["x-ket-errors"]
    assert "reauth_required" in errors and "payload_too_large" in errors
    assert operation(json, create)["x-ket-sensitive"] == true

    {:ok, list} = Ket.Ops.fetch("flags.list")
    errors = operation(json, list)["x-ket-errors"]
    refute "reauth_required" in errors or "payload_too_large" in errors
    refute Map.has_key?(operation(json, list), "x-ket-sensitive")
  end

  test "the session, catalog and plumbing routes are documented", %{json: json} do
    for {path, method} <- [
          {"/api/v1/me", "get"},
          {"/api/v1/instance", "get"},
          {"/api/v1/session", "post"},
          {"/api/v1/session/reauth", "post"},
          {"/api/v1/me/sessions/{id}", "delete"},
          {"/api/v1/ops", "get"}
        ],
        do: assert(get_in(json, ["paths", path, method]), "#{method} #{path}")

    assert %{"cookie" => %{"in" => "cookie", "name" => "ket_session"}} =
             json["components"]["securitySchemes"]

    assert Map.has_key?(json["components"]["schemas"]["Problem"]["properties"], "request_id")
  end
end
