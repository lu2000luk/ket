defmodule KetWeb.ApiSpecTest do
  use ExUnit.Case, async: true

  alias OpenApiSpex.Schema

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

    assert length(ids) ==
             length(Ket.Ops.all()) + length(KetWeb.ApiSpec.edge_routes()) +
               length(KetWeb.ApiSpec.api_routes())
  end

  test "Op metadata travels as x-ket-* vendor extensions; list Ops name their page", %{json: json} do
    op = get_in(json, ["paths", "/api/v1/environments/{env_id}/flags", "get"])

    assert %{
             "x-ket-permission" => "flags:read",
             "x-ket-scope" => "environment",
             "x-ket-risk" => "read",
             "x-ket-confirm" => "never",
             "x-ket-page" => %{"items" => "flags", "cursor" => "next"}
           } = op

    update = get_in(json, ["paths", "/api/v1/environments/{env_id}/flags/{key}", "patch"])
    assert update["x-ket-permission"] == "flags:write"
    refute Map.has_key?(update, "x-ket-page")

    # every Op with `limit`/`after` and one array in its output (or its `page_items`) is pageable; a chunked text
    # export (audit.export: `content` + `next`) has no items to page
    pageable =
      for op <- Ket.Ops.all(),
          Map.has_key?(op.input.schema().properties, :after),
          op.page_items || Enum.any?(Map.values(op.output.schema().properties || %{}), &array?/1),
          do: {op.name, KetWeb.ApiSpec.page(op.input.schema(), op.output.schema(), op.page_items)}

    assert pageable != []

    assert Enum.all?(pageable, fn {_, page} -> match?(%{"items" => _}, page) end),
           inspect(pageable)
  end

  test "the batch and document routes", %{json: json} do
    assert %{"operationId" => "api.batch"} = get_in(json, ["paths", "/api/v1/batch", "post"])

    assert %{"operationId" => "api.openapi", "security" => []} =
             get_in(json, ["paths", "/api/v1/openapi.json", "get"])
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

  test "common response fields without a description get one; an Op's own wins", %{json: json} do
    dashboard = json["components"]["schemas"]["Dashboard"]["properties"]
    assert dashboard["updated_at"]["description"] == "when it was last changed"
    assert dashboard["project_id"]["description"] =~ "prj_"
    # only names that mean the same everywhere
    refute dashboard["name"]["description"]
  end

  test "the committed priv/openapi/ket.json is current", %{json: json} do
    assert Jason.decode!(File.read!(@spec_file)) == json,
           "regenerate: MIX_ENV=test mix openapi.spec.json --spec KetWeb.ApiSpec --pretty priv/openapi/ket.json"
  end

  defp array?(%Schema{type: :array}), do: true
  defp array?(mod) when is_atom(mod) and mod not in [nil, true, false], do: array?(mod.schema())
  defp array?(_schema), do: false
end
