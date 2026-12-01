defmodule Ket.Ops.Page do
  @moduledoc false
  # the list Op pagination convention (01 §9.4, `Ket.Repo.Page`): input `limit`/`after` (and on searchable lists
  # `q`), output `next` (and `total` where the list counts its rows)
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
  # `input/0` plus the search text `q`, matched against `what` (e.g. "name or description")
  def search_input(what),
    do:
      Map.put(input(), :q, %Schema{
        type: :string,
        maxLength: 200,
        description: "search: case-insensitive substring of the #{what}"
      })

  @doc false
  def next,
    do: %Schema{
      type: :string,
      nullable: true,
      description: "pass as `after` for the next page; null on the last page"
    }

  @doc false
  def total,
    do: %Schema{
      type: :integer,
      nullable: true,
      minimum: 0,
      description: "rows matching the filters over all pages; null when not counted"
    }

  @doc false
  def opts(input), do: [limit: input.limit, after: input.after, q: Map.get(input, :q)]

  @doc false
  # a key whose grants narrow the list by name sees fewer rows than were counted: its total is unknown
  def total(%Ket.Actor{grants: :all}, n), do: n
  def total(_actor, _n), do: nil
end
