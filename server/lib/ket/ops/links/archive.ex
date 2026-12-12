defmodule Ket.Ops.Links.Archive do
  @moduledoc "Op `links.archive` (05 §14.2): stop a tracked link."

  alias Ket.Growth.Links
  alias Ket.Ops.Links.Item

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "LinksArchiveInput",
      type: :object,
      properties: Item.id_input(),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "links.archive",
    summary: "Archive a tracked link",
    description:
      "Archives a tracked link: /l/<slug> answers 404 from then on, on every node; its slug " <>
        "stays taken and its clicks stay in links.stats. Archiving twice is a no-op.",
    permission: "messaging:write",
    scope: :environment,
    input: Input,
    output: Item,
    http: {:post, "/api/v1/environments/:env_id/links/:id/archive"},
    risk: :write,
    toolset: :messaging,
    idempotent: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "aZ3kQ9x"},
        output: Item.example(%{archived_at: "2026-12-01T10:00:00.000000Z"}),
        note: "stop the link"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {old, new}} <- Links.archive(opts[:target].env_id, input.id) do
      if old.archived_at,
        do: {:ok, Links.render(new, opts[:target].env.settings), :unchanged},
        else:
          {:ok, Links.render(new, opts[:target].env.settings),
           %{slug: new.slug, archived_at: [nil, new.archived_at]}}
    end
  end
end
