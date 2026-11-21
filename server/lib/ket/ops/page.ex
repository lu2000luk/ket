defmodule Ket.Ops.Page do
  @moduledoc false
  # the list Op pagination convention (01 §9.4, `Ket.Repo.Page`): input `limit`/`after`, output `next`
  alias OpenApiSpex.Schema

  @doc false
  def input,
    do: %{
      limit: %Schema{
        type: :integer,
        minimum: 1,
        maximum: 200,
        description: "page size (default 50)"
      },
      after: %Schema{type: :string, description: "`next` of the previous page"}
    }

  @doc false
  def next,
    do: %Schema{
      type: :string,
      nullable: true,
      description: "pass as `after` for the next page; null on the last page"
    }

  @doc false
  def opts(input), do: [limit: input.limit, after: input.after]
end
