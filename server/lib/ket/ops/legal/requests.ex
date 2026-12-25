defmodule Ket.Ops.Legal.RequestItem do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Legal.Request
  alias Ket.Ops.Legal.Common
  alias OpenApiSpex.Schema

  @company ~w(legal_name address country registration_number vat_number website)a

  OpenApiSpex.schema(%{
    title: "LegalRequest",
    type: :object,
    properties: %{
      id: Common.string("`lrq_` id"),
      project_id: Common.string(""),
      type:
        Common.string(
          "objection: against an announced sub-processor change; document: an agreement asked for on a request page",
          %{enum: Request.types()}
        ),
      status:
        Common.string(
          "of an objection: needs_review, approved (accepted), rejected. Of a document: unverified, verified (the " <>
            "customer reads it), needs_review, approved (being issued), signing, signed, rejected, expired, spam",
          %{enum: Request.statuses()}
        ),
      reason:
        Common.nullable(
          "of a document, why it waits: approval, domain (the email domain is not tied to the company), party (it " <>
            "names party_id, from another domain), failed (see error), voided; or how it ended: member, declined, " <>
            "honeypot, too_fast, address_limit",
          %{enum: Request.reasons()}
        ),
      error:
        Common.nullable(
          "what stopped an approved document from being sent, fix it and approve again"
        ),
      page_id: Common.nullable("the request page (`lrp_`)"),
      template: Common.nullable("key of the template asked for"),
      envelope_id: Common.nullable("its signature (`lge_`)"),
      company: %Schema{
        type: :object,
        nullable: true,
        description: "the company as the customer typed it (documents)",
        properties: Map.new(@company, &{&1, Common.nullable("")})
      },
      title: Common.nullable("the signer's job title; null without `pii:read`"),
      vars: %Schema{
        type: :object,
        nullable: true,
        additionalProperties: true,
        description: "the template variables the customer filled in; null without `pii:read`"
      },
      custom: %Schema{
        type: :object,
        nullable: true,
        additionalProperties: true,
        description: "answers to the page's custom_fields; null without `pii:read`"
      },
      locale: Common.nullable(""),
      country: Common.nullable("where it was sent from"),
      verified_at: Common.at_or_null("the customer proved the email address"),
      document_id: Common.nullable(""),
      document_version: %Schema{
        type: :integer,
        nullable: true,
        description: "the version the notice was about"
      },
      party_id: Common.nullable("the customer whose contact sent it"),
      party_name: Common.nullable(""),
      subscriber_id: Common.nullable("the subscriber who sent it"),
      text: Common.nullable("what they wrote; null without `pii:read`"),
      name: Common.nullable("null without `pii:read`"),
      email: Common.nullable("where an answer goes; null when unknown, or without `pii:read`"),
      masked: %Schema{type: :boolean, description: "the caller lacks `pii:read`"},
      answer: Common.nullable("what the decision said to them"),
      decided_by: Common.nullable(""),
      decided_at: Common.at_or_null(""),
      created_at: Common.at("")
    }
  })

  @doc false
  def view(r, names, mask?) do
    body = if mask?, do: %{}, else: r.body

    r
    |> Map.take(
      ~w(id project_id type status reason error document_id document_version party_id subscriber_id page_id template
        envelope_id locale country verified_at decided_by decided_at)a
    )
    |> Map.merge(%{
      party_name: names[r.party_id],
      text: body["text"],
      name: if(body["name"] != "", do: body["name"]),
      email: body["email"],
      title: body["title"],
      vars: body["vars"],
      custom: body["custom"],
      company: company(r.body["company"]),
      answer: body["answer"],
      masked: mask?,
      created_at: r.inserted_at
    })
  end

  # a company's registered facts are no personal data, as in legal_parties
  defp company(nil), do: nil
  defp company(c), do: Map.new(@company, &{&1, c[to_string(&1)]})

  @doc false
  def one(r, opts),
    do: view(r, Common.party_names(r.project_id, [r]), opts[:mask_pii] != nil)

  @doc false
  def example(over \\ %{}) do
    Map.merge(
      %{
        id: "lrq_01h455vb4pex5vsknk084sn02q",
        project_id: Common.ids().project,
        type: "objection",
        status: "needs_review",
        reason: nil,
        error: nil,
        page_id: nil,
        template: nil,
        envelope_id: nil,
        company: nil,
        title: nil,
        vars: nil,
        custom: nil,
        locale: nil,
        country: nil,
        verified_at: nil,
        document_id: Common.ids().document,
        document_version: 2,
        party_id: Common.ids().party,
        party_name: "Example GmbH",
        subscriber_id: nil,
        text: "We do not agree to processing in the US without data residency.",
        name: "Erika Muster, Example GmbH",
        email: "privacy@example.com",
        masked: false,
        answer: nil,
        decided_by: nil,
        decided_at: nil,
        created_at: Common.now()
      },
      over
    )
  end

  @doc false
  def document_example(over \\ %{}) do
    %{
      type: "document",
      reason: "approval",
      document_id: nil,
      document_version: nil,
      party_id: nil,
      party_name: nil,
      page_id: "lrp_01h455vb4pex5vsknk084sn02q",
      template: "ket-dpa",
      company: %{
        legal_name: "Example GmbH",
        address: "Beispielweg 1, 10115 Berlin",
        country: "DE",
        registration_number: "HRB 12345",
        vat_number: nil,
        website: "https://example.com"
      },
      text: nil,
      name: "Erika Muster",
      title: "CEO",
      email: "erika@example.com",
      vars: %{},
      custom: %{},
      locale: "en",
      country: "DE",
      verified_at: Common.now()
    }
    |> Map.merge(over)
    |> example()
  end
end

defmodule Ket.Ops.Legal.RequestsList do
  @moduledoc "Op `legal_requests.list` (22 §13.2, §18)."

  alias Ket.Legal.Requests
  alias Ket.Ops.Legal.{Common, RequestItem}
  alias Ket.Ops.Page

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Legal.Request
    alias Ket.Ops.Legal.Common
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "LegalRequestsListInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          project_id: Common.project(),
          type: Common.string("", %{enum: Request.types()}),
          status: Common.string("", %{enum: Request.statuses()}),
          document_id: Common.string("`lgd_` id"),
          page_id: Common.string("`lrp_` id")
        }),
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.RequestItem
    alias Ket.Ops.Page
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "LegalRequestsPage",
      type: :object,
      properties: %{requests: %Schema{type: :array, items: RequestItem}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "legal_requests.list",
    summary: "List legal requests",
    description:
      "Lists what counterparties sent for a decision, newest first: documents asked for on a request page and objections " <>
        "to an announced sub-processor change. Filters: type, status, document_id, page_id. Texts, names and addresses are null without pii:read. Paged with limit/after.",
    permission: "legal:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/legal/requests"},
    risk: :read,
    toolset: :legal,
    pii_output: true,
    examples: [
      %{
        input: %{project_id: Common.ids().project, status: "needs_review"},
        output: %{requests: [RequestItem.document_example(), RequestItem.example()], next: nil},
        note: "what waits for a decision"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    pid = opts[:target].project_id
    filters = Map.take(input, [:type, :status, :document_id, :page_id])

    with {:ok, {rows, next}} <- Requests.list(pid, filters, Page.opts(input)) do
      names = Common.party_names(pid, rows)

      {:ok,
       %{
         requests: Enum.map(rows, &RequestItem.view(&1, names, opts[:mask_pii] != nil)),
         next: next
       }}
    end
  end
end

defmodule Ket.Ops.Legal.RequestsGet do
  @moduledoc "Op `legal_requests.get` (22 §13.2, §18)."

  alias Ket.Legal.Requests
  alias Ket.Ops.Legal.{Common, RequestItem}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "LegalRequestsGetInput",
      type: :object,
      properties: %{project_id: Common.project(), id: Common.string("`lrq_` id")},
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "legal_requests.get",
    summary: "Get a legal request",
    description:
      "Returns one request of a counterparty: what it is about, who sent it and what they wrote, and the decision. Text, " <>
        "name and address are null without pii:read.",
    permission: "legal:read",
    scope: :project,
    input: Input,
    output: RequestItem,
    http: {:get, "/api/v1/projects/:project_id/legal/requests/:id"},
    risk: :read,
    toolset: :legal,
    pii_output: true,
    examples: [
      %{
        input: %{project_id: Common.ids().project, id: "lrq_01h455vb4pex5vsknk084sn02q"},
        output: RequestItem.example(),
        note: "an objection"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, r} <- Requests.get(opts[:target].project_id, input.id),
         do: {:ok, RequestItem.one(r, opts)}
  end
end

defmodule Ket.Ops.Legal.RequestsApprove do
  @moduledoc "Op `legal_requests.approve` (22 §13.2, §18)."

  alias Ket.Legal.Requests
  alias Ket.Ops.Legal.{Common, RequestItem}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "LegalRequestsApproveInput",
      type: :object,
      properties: %{
        project_id: Common.project(),
        id: Common.string("`lrq_` id"),
        answer:
          Common.string(
            "an objection: mailed to who sent it; a document: the message in the signing email",
            %{
              minLength: 1,
              maxLength: 5000
            }
          )
      },
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "legal_requests.approve",
    summary: "Accept a legal request",
    description:
      "Accepts a request that needs review. A document is issued and sent for signature in the background: the request " <>
        "becomes signing, or needs_review again with error; refused here when the text would print empty values. For an objection this records that you follow it: change the integration or " <>
        "agree on something yourself, Ket changes nothing. answer is mailed to the sender. Final.",
    permission: "legal:admin",
    scope: :project,
    input: Input,
    output: RequestItem,
    http: {:post, "/api/v1/projects/:project_id/legal/requests/:id/approve"},
    risk: :egress,
    confirm: :always,
    toolset: :legal,
    pii_output: true,
    undo: :irreversible,
    examples: [
      %{
        input: %{
          project_id: Common.ids().project,
          id: "lrq_01h455vb4pex5vsknk084sn02q",
          answer: "Your data stays in the EU region: we turned the provider off for your account."
        },
        output:
          RequestItem.example(%{
            status: "approved",
            answer:
              "Your data stays in the EU region: we turned the provider off for your account.",
            decided_by: Common.ids().member,
            decided_at: Common.now()
          }),
        note: "with an answer"
      },
      %{
        input: %{project_id: Common.ids().project, id: "lrq_01h455vb4pex5vsknk084sn02q"},
        output:
          RequestItem.document_example(%{
            status: "approved",
            reason: nil,
            decided_by: Common.ids().member,
            decided_at: Common.now()
          }),
        note: "a DPA: it goes to the customer for signature"
      }
    ]

  @impl true
  def run(actor, input, opts), do: decide(actor, input, opts, "approved")

  @doc false
  def decide(actor, input, opts, status) do
    with {:ok, r} <- Requests.get(opts[:target].project_id, input.id),
         {:ok, new} <- Requests.decide(r, status, input.answer, actor.id),
         # the answer is a text to a person: the audit log only says there was one
         do:
           {:ok, RequestItem.one(new, opts),
            %{status: [r.status, status], answered: [false, input.answer != nil]}}
  end
end

defmodule Ket.Ops.Legal.RequestsReject do
  @moduledoc "Op `legal_requests.reject` (22 §13.2, §18)."

  alias Ket.Ops.Legal.{Common, RequestItem, RequestsApprove}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "LegalRequestsRejectInput",
      type: :object,
      properties: %{
        project_id: Common.project(),
        id: Common.string("`lrq_` id"),
        answer:
          Common.string(
            "the reason, mailed to who sent it; needed for a document, shown on its status page",
            %{
              minLength: 1,
              maxLength: 5000
            }
          )
      },
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "legal_requests.reject",
    summary: "Reject a legal request",
    description:
      "Rejects a request that needs review; answer is mailed to the sender, a document needs one. An agreement may let a customer end it when " <>
        "you keep a sub-processor it objected to: check the DPA first. Final.",
    permission: "legal:admin",
    scope: :project,
    input: Input,
    output: RequestItem,
    http: {:post, "/api/v1/projects/:project_id/legal/requests/:id/reject"},
    risk: :egress,
    confirm: :always,
    toolset: :legal,
    pii_output: true,
    undo: :irreversible,
    examples: [
      %{
        input: %{project_id: Common.ids().project, id: "lrq_01h455vb4pex5vsknk084sn02q"},
        output:
          RequestItem.example(%{
            status: "rejected",
            decided_by: Common.ids().member,
            decided_at: Common.now()
          }),
        note: "without an answer"
      }
    ]

  @impl true
  def run(actor, input, opts), do: RequestsApprove.decide(actor, input, opts, "rejected")
end

defmodule Ket.Ops.Legal.RequestsMarkSpam do
  @moduledoc "Op `legal_requests.mark_spam` (22 §16, §18)."

  alias Ket.Legal.Requests
  alias Ket.Ops.Legal.{Common, RequestItem}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "LegalRequestsMarkSpamInput",
      type: :object,
      properties: %{project_id: Common.project(), id: Common.string("`lrq_` id")},
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "legal_requests.mark_spam",
    summary: "Mark a legal request as spam",
    description:
      "Ends a document request that is not decided yet as spam. Nobody is told; the request is erased after the page's " <>
        "protection.retention_days. Final.",
    permission: "legal:admin",
    scope: :project,
    input: Input,
    output: RequestItem,
    http: {:post, "/api/v1/projects/:project_id/legal/requests/:id/mark_spam"},
    risk: :destructive,
    toolset: :legal,
    pii_output: true,
    undo: :irreversible,
    examples: [
      %{
        input: %{project_id: Common.ids().project, id: "lrq_01h455vb4pex5vsknk084sn02q"},
        output: RequestItem.document_example(%{status: "spam", reason: "member"}),
        note: "somebody's nonsense"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, r} <- Requests.get(opts[:target].project_id, input.id),
         {:ok, new} <- Requests.mark_spam(r),
         do: {:ok, RequestItem.one(new, opts), %{status: [r.status, "spam"]}}
  end
end

defmodule Ket.Ops.Legal.RequestsResendVerification do
  @moduledoc "Op `legal_requests.resend_verification` (22 §16, §18)."

  alias Ket.Legal.{RequestFlow, Requests}
  alias Ket.Ops.Legal.{Common, RequestItem}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "LegalRequestsResendVerificationInput",
      type: :object,
      properties: %{project_id: Common.project(), id: Common.string("`lrq_` id")},
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "legal_requests.resend_verification",
    summary: "Send a legal request's verification again",
    description:
      "Mails the customer of an unverified document request a new link or code, also past the page's email limits, and " <>
        "gives the request its full time again.",
    permission: "legal:admin",
    scope: :project,
    input: Input,
    output: RequestItem,
    http: {:post, "/api/v1/projects/:project_id/legal/requests/:id/resend_verification"},
    risk: :egress,
    toolset: :legal,
    pii_output: true,
    undo: :irreversible,
    examples: [
      %{
        input: %{project_id: Common.ids().project, id: "lrq_01h455vb4pex5vsknk084sn02q"},
        output:
          RequestItem.document_example(%{status: "unverified", reason: nil, verified_at: nil}),
        note: "the mail got lost"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, r} <- Requests.get(opts[:target].project_id, input.id),
         :ok <- RequestFlow.resend(r, true),
         do: {:ok, RequestItem.one(r, opts), %{verification_sent: [nil, true]}}
  end
end
