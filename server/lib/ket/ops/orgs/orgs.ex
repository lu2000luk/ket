defmodule Ket.Ops.Orgs.Output do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "Org",
    type: :object,
    properties: %{
      id: %Schema{type: :string},
      slug: %Schema{type: :string},
      name: %Schema{type: :string},
      inserted_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @doc false
  def render(org), do: Map.take(org, [:id, :slug, :name, :inserted_at, :updated_at])

  @doc false
  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: "org_01h455vb4pex5vsknk084sn02q",
          slug: "acme",
          name: "Acme",
          inserted_at: "2026-03-01T10:00:00.000Z",
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        extra
      )
end

defmodule Ket.Ops.Orgs.Get do
  @moduledoc "Op `orgs.get` (08 §2.5 `/:org/settings/general`)."
  alias Ket.Ops.Orgs.Output
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "OrgGetInput",
      type: :object,
      properties: %{org_id: %Schema{type: :string, description: "Org id (`org_...`)"}},
      required: [:org_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "orgs.get",
    summary: "Get an organization",
    description: "The organization's id, slug and name. Needs read access at the org level.",
    permission: "projects:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id"},
    risk: :read,
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q"},
        output: Output.example(),
        note: "an org"
      }
    ]

  @impl true
  def run(_actor, _input, opts),
    do: {:ok, opts[:target].org_id |> Ket.Tenancy.get_org() |> Output.render()}
end

defmodule Ket.Ops.Orgs.Update do
  @moduledoc "Op `orgs.update` (08 §2.5 `/:org/settings/general`)."
  alias Ket.Ops.Orgs.Output
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "OrgUpdateInput",
      type: :object,
      properties: %{
        org_id: %Schema{type: :string, description: "Org id (`org_...`)"},
        name: %Schema{type: :string, minLength: 1, maxLength: 200},
        slug: %Schema{
          type: :string,
          pattern: "^[a-z0-9][a-z0-9-]*$",
          maxLength: 63,
          description: "changes every dashboard URL and git clone URL of the org"
        }
      },
      required: [:org_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "orgs.update",
    summary: "Rename an organization or change its slug",
    description: """
    Changes the organization's display name and/or slug. The slug is part of every dashboard URL and git clone
    URL (`/<org>/<project>.git`), so old links stop working; reserved words are refused. Needs org owner or admin.
    """,
    permission: "projects:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:patch, "/api/v1/orgs/:org_id"},
    risk: :write,
    confirm: :always,
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q", name: "Acme Corp"},
        output: Output.example(%{name: "Acme Corp"}),
        note: "rename"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    org = Ket.Tenancy.get_org(opts[:target].org_id)
    attrs = input |> Ket.Op.params() |> Map.take([:name, :slug])

    with {:ok, updated} <- Ket.Tenancy.update_org(org, attrs),
         do: {:ok, Output.render(updated), changes(org, updated, Map.keys(attrs))}
  end

  @doc false
  def changes(old, new, fields),
    do:
      for(
        f <- fields,
        Map.get(old, f) != Map.get(new, f),
        into: %{},
        do: {f, [Map.get(old, f), Map.get(new, f)]}
      )
end
