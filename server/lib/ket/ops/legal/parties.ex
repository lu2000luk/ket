defmodule Ket.Ops.Legal.PartyItem do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Legal.Common
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "LegalParty",
    type: :object,
    properties:
      Map.merge(Common.party_fields(true), %{
        id: Common.string("`lgp_` id"),
        project_id: Common.string(""),
        masked: %Schema{
          type: :boolean,
          description: "people are stored but hidden: the caller lacks `pii:read`"
        },
        created_by: Common.nullable(""),
        created_at: Common.at(""),
        updated_at: Common.at("")
      })
  })
end

defmodule Ket.Ops.Legal.PartiesList do
  @moduledoc "Op `legal_parties.list` (22 §18)."

  alias Ket.Legal.Parties
  alias Ket.Ops.Legal.Common
  alias Ket.Ops.Page

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "LegalPartiesListInput",
      type: :object,
      properties:
        Map.merge(Page.search_input("legal name, registration or VAT number"), %{
          project_id: Common.project(),
          group_key: Common.string("only parties linked to this group key")
        }),
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.PartyItem
    alias Ket.Ops.Page
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "LegalPartiesPage",
      type: :object,
      properties: %{parties: %Schema{type: :array, items: PartyItem}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "legal_parties.list",
    summary: "List legal counterparties",
    description:
      "Lists the companies the project signs legal documents with, by legal name. Signatory and contacts are personal " <>
        "data: without pii:read they are empty and masked is true. Paged with limit/after.",
    permission: "legal:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/legal/parties"},
    risk: :read,
    toolset: :legal,
    pii_output: true,
    examples: [
      %{
        input: %{project_id: Common.ids().project, q: "example"},
        output: %{parties: [Common.party_example()], next: nil},
        note: "search by name"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {rows, next}} <-
           Parties.list(opts[:target].project_id, %{group_key: input.group_key}, Page.opts(input)) do
      mask? = opts[:mask_pii] != nil
      {:ok, %{parties: Enum.map(rows, &Common.party_view(&1, mask?)), next: next}}
    end
  end
end

defmodule Ket.Ops.Legal.PartiesGet do
  @moduledoc "Op `legal_parties.get` (22 §18)."

  alias Ket.Legal.Parties
  alias Ket.Ops.Legal.{Common, PartyItem}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "LegalPartiesGetInput",
      type: :object,
      properties: %{project_id: Common.project(), id: Common.party_id()},
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "legal_parties.get",
    summary: "Get a legal counterparty",
    description:
      "Returns a counterparty: legal name, address, country, registration and VAT numbers, website, linked group, " <>
        "signatory and contacts (empty with masked true without pii:read).",
    permission: "legal:read",
    scope: :project,
    input: Input,
    output: PartyItem,
    http: {:get, "/api/v1/projects/:project_id/legal/parties/:id"},
    risk: :read,
    toolset: :legal,
    pii_output: true,
    examples: [
      %{
        input: %{project_id: Common.ids().project, id: Common.ids().party},
        output: Common.party_example(),
        note: "one party"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, p} <- Parties.get(opts[:target].project_id, input.id),
         do: {:ok, Common.party_view(p, opts[:mask_pii] != nil)}
  end
end

defmodule Ket.Ops.Legal.PartiesCreate do
  @moduledoc "Op `legal_parties.create` (22 §18)."

  alias Ket.Legal.Parties
  alias Ket.Op
  alias Ket.Ops.Legal.{Common, PartyItem}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "LegalPartiesCreateInput",
      type: :object,
      properties: Map.put(Common.party_fields(false), :project_id, Common.project()),
      required: [:project_id, :legal_name],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "legal_parties.create",
    summary: "Add a legal counterparty",
    description: """
    Adds a company to sign legal documents with. Templates print its fields as party.legal_name, party.address,
    party.country, party.registration_number, party.vat_number, party.website, party.signatory_name / _title / _email and
    party.contact_name / _email (the first contact). Signatory and contacts are stored encrypted. group_type and
    group_key link the customer's account in Ket.
    """,
    permission: "legal:write",
    scope: :project,
    input: Input,
    output: PartyItem,
    http: {:post, "/api/v1/projects/:project_id/legal/parties"},
    risk: :write,
    toolset: :legal,
    pii_output: true,
    undo: {:inverse, "legal_parties.delete"},
    examples: [
      %{
        input:
          Common.party_example()
          |> Map.take(
            ~w(project_id legal_name address country registration_number signatory contacts)a
          ),
        output: Common.party_example(),
        note: "a new customer"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    attrs = input |> Op.params() |> Map.delete(:project_id)

    with {:ok, p} <- Parties.create(opts[:target].project_id, attrs, actor.id) do
      {:ok, Common.party_view(p, opts[:mask_pii] != nil), %{legal_name: [nil, p.legal_name]}}
    end
  end
end

defmodule Ket.Ops.Legal.PartiesUpdate do
  @moduledoc "Op `legal_parties.update` (22 §18)."

  alias Ket.Legal.{Parties, Party}
  alias Ket.Op
  alias Ket.Ops.Legal.{Common, PartyItem}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "LegalPartiesUpdateInput",
      type: :object,
      properties:
        Map.merge(Common.party_fields(true), %{
          project_id: Common.project(),
          id: Common.party_id()
        }),
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "legal_parties.update",
    summary: "Change a legal counterparty",
    description:
      "Changes a counterparty. Omitted fields are kept, null clears one; signatory and contacts replace the stored ones. " <>
        "Documents already rendered keep their text: render them again to use the new details.",
    permission: "legal:write",
    scope: :project,
    input: Input,
    output: PartyItem,
    http: {:patch, "/api/v1/projects/:project_id/legal/parties/:id"},
    risk: :write,
    toolset: :legal,
    pii_output: true,
    idempotent: true,
    examples: [
      %{
        input: %{
          project_id: Common.ids().project,
          id: Common.ids().party,
          vat_number: "DE123456789"
        },
        output: Common.party_example(),
        note: "add the VAT number"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    fields = [:signatory, :contacts, :notices | Party.fields()]
    attrs = input |> Op.params() |> Map.take(fields) |> Map.merge(Op.nulls(opts, fields))

    with {:ok, p} <- Parties.get(opts[:target].project_id, input.id),
         {:ok, new} <- Parties.update(p, attrs) do
      company = for k <- [:notices | Party.fields()], Map.get(p, k) != Map.get(new, k), do: k

      # people are named in the audit log as changed, never with their data
      changes =
        Map.new(company, &{&1, [Map.get(p, &1), Map.get(new, &1)]})
        |> Map.merge(if p.people == new.people, do: %{}, else: %{people: ["…", "changed"]})

      {:ok, Common.party_view(new, opts[:mask_pii] != nil), changes}
    end
  end
end

defmodule Ket.Ops.Legal.PartiesDelete do
  @moduledoc "Op `legal_parties.delete` (22 §18)."

  alias Ket.Legal.Parties
  alias Ket.Ops.Legal.{Common, PartyItem}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "LegalPartiesDeleteInput",
      type: :object,
      properties: %{project_id: Common.project(), id: Common.party_id()},
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "legal_parties.delete",
    summary: "Delete a legal counterparty",
    description:
      "Deletes a counterparty and erases the data of its people. Refused while it has documents that are not archived; " <>
        "archived documents keep their text and PDF. Cannot be undone.",
    permission: "legal:delete",
    scope: :project,
    input: Input,
    output: PartyItem,
    http: {:delete, "/api/v1/projects/:project_id/legal/parties/:id"},
    risk: :destructive,
    confirm: :destructive,
    toolset: :legal,
    pii_output: true,
    undo: :irreversible,
    examples: [
      %{
        input: %{project_id: Common.ids().project, id: Common.ids().party},
        output: Common.party_example(%{signatory: nil, contacts: []}),
        note: "the deleted party, without its people"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, p} <- Parties.get(opts[:target].project_id, input.id),
         {:ok, gone} <- Parties.delete(p) do
      {:ok, Common.party_view(%{gone | people: %{}}, false), %{legal_name: [p.legal_name, nil]}}
    end
  end
end
