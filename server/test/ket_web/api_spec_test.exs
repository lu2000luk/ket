defmodule KetWeb.ApiSpecTest do
  use ExUnit.Case, async: true

  @spec_file Path.expand("../../priv/openapi/ket.json", __DIR__)

  setup_all do
    spec = KetWeb.ApiSpec.spec()

    # the same map the `openapi.spec.json` task writes (vendor extensions such as x-struct included)
    %{
      spec: spec,
      json:
        spec
        |> OpenApiSpex.OpenApi.to_map(vendor_extensions: true)
        |> Jason.encode!()
        |> Jason.decode!()
    }
  end

  test "one operation per Op, at its http method and path", %{json: json} do
    for op <- Ket.Ops.all() do
      {method, path} = op.http
      path = Regex.replace(~r/:([a-z_][a-z0-9_]*)/, path, "{\\1}")

      assert %{"operationId" => name, "responses" => %{"200" => _, "default" => _}} =
               get_in(json, ["paths", path, to_string(method)]),
             "#{op.name} is not at #{method} #{path}"

      assert name == op.name
    end
  end

  test "operation ids are unique", %{json: json} do
    ids = for {_, item} <- json["paths"], {_, %{"operationId" => id}} <- item, do: id
    assert ids == Enum.uniq(ids)
    assert length(ids) == length(Ket.Ops.all()) + length(KetWeb.ApiSpec.edge_routes())
  end

  test "the edge routes are documented", %{json: json} do
    for {method, path} <- KetWeb.ApiSpec.edge_routes(),
        do: assert(get_in(json, ["paths", path, to_string(method)]), "#{method} #{path}")

    assert get_in(json, ["paths", "/i/v1/batch", "post", "requestBody"])
  end

  test "path params are declared and GET inputs become query params", %{json: json} do
    op = get_in(json, ["paths", "/api/v1/environments/{env_id}/flags", "get"])

    assert %{"in" => "path", "required" => true} =
             Enum.find(op["parameters"], &(&1["name"] == "env_id"))

    assert %{"in" => "query"} = Enum.find(op["parameters"], &(&1["name"] == "archived"))

    post = get_in(json, ["paths", "/api/v1/projects/{project_id}/cohorts", "post"])
    body = post["requestBody"]["content"]["application/json"]["schema"]
    refute Map.has_key?(body["properties"], "project_id")
    assert Map.has_key?(body["properties"], "name")
  end

  test "schema references resolve", %{json: json} do
    refs =
      json
      |> Jason.encode!()
      |> then(&Regex.scan(~r{"#/components/schemas/([^"]+)"}, &1, capture: :all_but_first))
      |> List.flatten()
      |> Enum.uniq()

    assert refs -- Map.keys(json["components"]["schemas"]) == []
  end

  test "the committed priv/openapi/ket.json is current", %{json: json} do
    assert Jason.decode!(File.read!(@spec_file)) == json,
           "regenerate: MIX_ENV=test mix openapi.spec.json --spec KetWeb.ApiSpec --pretty priv/openapi/ket.json"
  end
end
