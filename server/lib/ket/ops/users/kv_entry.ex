defmodule Ket.Ops.Users.KvEntry do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "UserKvEntry",
    type: :object,
    properties: %{
      key: %Schema{type: :string},
      value: %Schema{description: "any JSON value"},
      version: %Schema{type: :integer, nullable: true, description: "CAS token (`if_match`)"},
      expires_at: %Schema{type: :string, format: :"date-time", nullable: true}
    }
  })
end
