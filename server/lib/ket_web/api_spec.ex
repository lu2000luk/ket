defmodule KetWeb.ApiSpec do
  @moduledoc """
  OpenAPI document for the REST API (01 §9.4). No routes yet; paths are added with the router.

  Regenerate the committed file with `mix openapi.spec.json --spec KetWeb.ApiSpec --pretty priv/openapi/ket.json`.
  """
  @behaviour OpenApiSpex.OpenApi

  alias OpenApiSpex.{Info, OpenApi}

  @impl true
  def spec do
    %OpenApi{info: %Info{title: "Ket", version: "0.1.0"}, paths: %{}}
    |> OpenApiSpex.resolve_schema_modules()
  end
end
