defmodule Ket.Ops.Legal.EnvelopeView do
  @moduledoc false
  # schemas and views of the e-signature Ops (22 §18, #426)
  alias Ket.{Actor, Error}
  alias Ket.Legal.{Envelope, Envelopes, Provider, Settings, Signature, SignText}
  alias Ket.Ops.Legal.Common
  alias OpenApiSpex.Schema

  @id "lge_01h455vb4pex5vsknk084sn02q"
  @signer "lgs_01h455vb4pex5vsknk084sn02q"
  @sha "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08"

  def id, do: @id
  def signer, do: @signer
  def sha, do: @sha

  def envelope_id, do: Common.string("envelope id (`lge_...`)")

  # --- inputs -------------------------------------------------------------------------------------------------------

  @doc false
  # what `create`, `update` and `request` take besides the document
  def options do
    %{
      signers: %Schema{
        type: :array,
        minItems: 1,
        maxItems: Settings.signing_range("max_signers").last,
        description:
          "who signs, in signing order; members who sign automatically come after the others and copies (cc) last",
        items: %Schema{
          type: :object,
          properties: %{
            role:
              Common.string(
                "whose signature box they fill; cc only gets the signed copy (default party)",
                %{enum: Envelopes.roles()}
              ),
            name: Common.string("full name", %{maxLength: 100}),
            email: Common.string("address the signing link goes to", %{maxLength: 320}),
            title: Common.string("job title, for the certificate", %{maxLength: 200}),
            member_id:
              Common.string(
                "a signing authority of the project (`mem_...`) who signs in the dashboard, instead of name and email"
              ),
            auto: %Schema{
              type: :boolean,
              description:
                "member_id only: sign with the signature they stored, after everybody else (they allowed it)"
            },
            verification:
              Common.string(
                "link_and_code: a code is emailed when the link is opened; link: the link alone (default: the setting)",
                %{enum: Settings.signing_range("verification")}
              ),
            access_code:
              Common.string(
                "a code you tell the signer yourself (4 to 64 characters), asked before the document shows",
                %{maxLength: 64}
              )
          },
          additionalProperties: false
        }
      },
      order:
        Common.string("ask one after the other (default) or all at once", %{
          enum: ~w(sequential parallel)
        }),
      message:
        Common.string("a note to the signers in the email", %{maxLength: 2000, nullable: true}),
      locale: Common.locale(),
      provider:
        Common.string(
          "who collects the signatures: ket (the built-in e-signature) or the id or name of an integration that provides esign (DocuSign, Dropbox Sign, Documenso, OpenSign); default: legal_settings esign_provider",
          %{maxLength: 100}
        ),
      embedded: %Schema{
        type: :boolean,
        description:
          "integrations only: nobody is mailed, your app sends each signer to legal_envelopes.signing_url (default false)"
      },
      return_url:
        Common.string("integrations only: where a signer goes after signing", %{
          maxLength: 2000,
          nullable: true
        }),
      expiry_days: ranged("expiry_days", "days the signers have (default: the setting)"),
      reminder_days: ranged("reminder_days", "days between reminders; 0: none"),
      reminder_max: ranged("reminder_max", "most reminders per signer"),
      fields: %Schema{
        type: :array,
        maxItems: 200,
        description:
          "boxes on an uploaded PDF, in points from the bottom left corner of the page (a rendered document has its signature tags)",
        items: %Schema{
          type: :object,
          properties: %{
            signer: Common.number("whose: 1 is the first signer of the envelope"),
            kind: Common.string("what goes into the box", %{enum: Envelopes.field_kinds()}),
            page: Common.number("1-based page"),
            x: %Schema{type: :number, description: "points from the left edge"},
            y: %Schema{type: :number, description: "points from the bottom edge"},
            w: %Schema{type: :number, description: "width in points"},
            h: %Schema{type: :number, description: "height in points"},
            label: Common.string("text: what to fill in", %{maxLength: 200}),
            required: %Schema{type: :boolean, description: "text: default true"}
          },
          required: [:signer, :kind, :page, :x, :y, :w, :h],
          additionalProperties: false
        }
      }
    }
  end

  defp ranged(key, what) do
    r = Settings.signing_range(key)
    Common.number(what, %{minimum: r.first, maximum: r.last})
  end

  @doc false
  def signature do
    %{
      kind:
        Common.string("typed: your name in a handwriting; drawn: your strokes", %{
          enum: ~w(typed drawn)
        }),
      name: Common.string("your full name", %{maxLength: 100}),
      hand: Common.string("typed: the handwriting", %{enum: Signature.hands()}),
      strokes: %Schema{
        type: :array,
        maxItems: 200,
        description: "drawn: lines as [x, y] points on an area 600 wide",
        items: %Schema{
          type: :array,
          items: %Schema{type: :array, minItems: 2, maxItems: 2, items: %Schema{type: :number}}
        }
      },
      initials: Common.string("when the document asks for them", %{maxLength: 6})
    }
  end

  @keys ~w(signers order message locale provider embedded return_url expiry_days reminder_days reminder_max fields)a

  @doc false
  # the options the caller sent, for `Envelopes.build/3` and `rebuild/3`
  def attrs(input, opts),
    do:
      input
      |> Ket.Op.params()
      |> Map.take(@keys)
      |> Map.merge(Ket.Op.nulls(opts, [:message, :return_url]))

  @doc false
  # an access code is a secret between the sender and the signer: a model never passes one (07 §2.1)
  def no_model_codes(actor, input) do
    if Actor.model?(actor) and Enum.any?(input.signers || [], & &1[:access_code]),
      do:
        {:error,
         Error.new(
           :input_required,
           "a signer's access_code must be entered by a human: leave it out, a member adds it before sending"
         )},
      else: :ok
  end

  @doc false
  # signing is personal (22 §14.1): a signed-in member at the dashboard, never a token, a script or a model
  def member(%Actor{kind: :member, key_id: nil}), do: :ok

  def member(_),
    do:
      {:error,
       Error.new(
         :forbidden,
         "only a member signed in to the dashboard can do this, for themselves: API keys, agents and MCP clients cannot"
       )}

  @doc false
  # wrong input of a signature form, in the words the signing page uses
  def invalid(errors) do
    texts =
      Map.new(errors, fn {k, key} -> {k, SignText.t("en", key, %{"label" => k})} end)

    {:error, Error.new(:invalid_input, texts |> Map.values() |> Enum.join(" "), %{errors: texts})}
  end

  # --- outputs ------------------------------------------------------------------------------------------------------

  def properties do
    %{
      id: Common.string("`lge_` id"),
      project_id: Common.string("Project id"),
      document_id: Common.string("the document that is signed (`lgd_...`)"),
      document_number: Common.string("number of the document, e.g. `DPA-2026-0001`"),
      document_title: Common.string("title of the document"),
      version:
        Common.number("the version that is signed; of a draft, the one it was checked with"),
      provider: Common.string("ket: the built-in e-signature; else the integration (`int_...`)"),
      external_id:
        Common.nullable("the integration's id of it; null: Ket's own, or not handed over yet"),
      embedded: %Schema{
        type: :boolean,
        description: "the integration mails nobody: signers come from your app (signing_url)"
      },
      return_url: Common.nullable("where a signer goes after signing at the integration"),
      certificate: %Schema{
        type: :boolean,
        description:
          "the integration gave a certificate file (download with file: certificate); Ket's own is part of the PDF"
      },
      status: Common.string("in_progress: somebody signed", %{enum: Envelope.statuses()}),
      order:
        Common.string("sequential: one after another; parallel: all at once", %{
          enum: ~w(sequential parallel)
        }),
      locale: Common.string("language of the emails and the signing page"),
      message: Common.nullable("your words in the emails"),
      expiry_days: Common.number("days the signers have"),
      reminder_days: Common.number("days between reminders; 0: none"),
      reminder_max: Common.number("most reminders per signer"),
      sent_at: Common.at_or_null("when it was sent; null: a draft"),
      expires_at: Common.at_or_null("when signing ends"),
      completed_at: Common.at_or_null("when everybody had signed and the PDF was made"),
      closed_at: Common.at_or_null("when it was declined, voided or expired, or failed"),
      void_reason: Common.nullable("why it was voided"),
      error:
        Common.nullable(
          "why it failed, or what does not work right now (the signed PDF, the integration); tried again every hour"
        ),
      sha256: Common.nullable("SHA-256 of the signed PDF"),
      bytes: %Schema{type: :integer, nullable: true, description: "size of the signed PDF"},
      signers: %Schema{
        type: :array,
        description: "in the order they sign, copies last",
        items: %Schema{
          type: :object,
          properties: %{
            id: Common.string("`lgs_` id"),
            position: Common.number("place in the order, from 1"),
            role:
              Common.string("which signature boxes are theirs; cc only gets the signed PDF", %{
                enum: Envelopes.roles()
              }),
            status:
              Common.string("waiting: not their turn yet; copy: only gets the signed PDF", %{
                enum: ~w(waiting notified opened verified signed declined copy)
              }),
            verification:
              Common.string("how they prove who they are; provider: as the integration asks", %{
                enum: ~w(link_and_code link member provider)
              }),
            access_code: %Schema{type: :boolean, description: "an access code is asked"},
            member_id:
              Common.nullable("the member who signs for the owner; null: signs by email"),
            auto: %Schema{
              type: :boolean,
              description: "signs with their stored signature after everybody else"
            },
            name: Common.nullable("null without `pii:read`"),
            email: Common.nullable("null without `pii:read`"),
            title: Common.nullable("their title in the company"),
            signature_kind: Common.nullable("how they signed", %{enum: ~w(typed drawn)}),
            reason: Common.nullable("why they declined"),
            locked: %Schema{
              type: :boolean,
              description: "too many wrong codes: legal_envelopes.remind lets them try again"
            },
            reminders: Common.number("sent so far"),
            notified_at: Common.at_or_null("when they were asked"),
            opened_at: Common.at_or_null("when they opened the link"),
            signed_at: Common.at_or_null("when they signed"),
            declined_at: Common.at_or_null("when they declined")
          }
        }
      },
      fields: %Schema{
        type: :array,
        description: "the boxes; empty for a rendered document until it is sent",
        items: %Schema{type: :object, additionalProperties: true}
      },
      masked: %Schema{type: :boolean, description: "the caller lacks `pii:read`"},
      created_by: Common.nullable("who made it: a member, a key or a script"),
      created_at: Common.at("when it was made"),
      updated_at: Common.at("when it last changed")
    }
  end

  @doc false
  def views(envelopes, mask?) do
    with {:ok, signers} <- Envelopes.signers(envelopes) do
      subjects = Envelopes.subjects(envelopes)
      limits = Map.new(envelopes, &{&1.project_id, Envelopes.limits(&1.project_id)})

      {:ok,
       Enum.map(envelopes, fn e ->
         view(e, subjects[e.id], signers[e.id] || [], limits[e.project_id], mask?)
       end)}
    end
  end

  @doc false
  def one(e, opts), do: with({:ok, [v]} <- views([e], opts[:mask_pii] != nil), do: {:ok, v})

  @doc false
  # an Op's answer with the change of its status
  def result(e, opts, from),
    do: with({:ok, v} <- one(e, opts), do: {:ok, v, %{status: [from, e.status]}})

  defp view(e, subject, signers, limits, mask?) do
    e
    |> Map.take(
      ~w(id project_id document_id provider embedded return_url status order locale message expiry_days reminder_days reminder_max sent_at
         expires_at completed_at closed_at void_reason error fields created_by updated_at)a
    )
    |> Map.merge(%{
      document_number: subject.number,
      document_title: subject.title,
      version: subject.version,
      external_id: Provider.external_id(e),
      certificate: e.certificate_key != nil,
      sha256: e.final_sha256,
      bytes: e.final_bytes,
      signers: Enum.map(signers, &signer(&1, limits, mask?)),
      masked: mask?,
      created_at: e.inserted_at
    })
  end

  defp signer(s, limits, mask?) do
    person = if mask?, do: %{}, else: s.data

    s
    |> Map.take(
      ~w(id position role status verification member_id auto signature_kind reminders notified_at opened_at signed_at
         declined_at)a
    )
    |> Map.merge(%{
      access_code: s.access_hash != nil,
      name: person["name"],
      email: person["email"],
      title: person["title"],
      reason: person["reason"],
      locked:
        s.access_attempts >= limits["access_attempts"] or
          s.code_attempts >= limits["code_attempts"] or
          s.codes_sent >= limits["codes_max"]
    })
  end

  def example(over \\ %{}) do
    Map.merge(
      %{
        id: @id,
        project_id: Common.ids().project,
        document_id: Common.ids().document,
        document_number: "DPA-2026-0001",
        document_title: "Data Processing Agreement",
        version: 1,
        provider: "ket",
        external_id: nil,
        embedded: false,
        return_url: nil,
        certificate: false,
        status: "sent",
        order: "sequential",
        locale: "en",
        message: "Please sign by Friday.",
        expiry_days: 30,
        reminder_days: 3,
        reminder_max: 3,
        sent_at: Common.now(),
        expires_at: "2027-01-09T09:00:00.000000Z",
        completed_at: nil,
        closed_at: nil,
        void_reason: nil,
        error: nil,
        sha256: nil,
        bytes: nil,
        signers: [
          signer_example(),
          signer_example(%{
            id: "lgs_01h455vb4pex5vsknk084sn03q",
            position: 2,
            role: "owner",
            status: "waiting",
            verification: "member",
            member_id: Common.ids().member,
            name: "Jo Doe",
            email: "jo@acme.example",
            title: nil,
            notified_at: nil
          })
        ],
        fields: [],
        masked: false,
        created_by: Common.ids().member,
        created_at: Common.now(),
        updated_at: Common.now()
      },
      over
    )
  end

  defp signer_example(over \\ %{}) do
    Map.merge(
      %{
        id: @signer,
        position: 1,
        role: "party",
        status: "notified",
        verification: "link_and_code",
        access_code: false,
        member_id: nil,
        auto: false,
        name: "Erika Muster",
        email: "erika@example.com",
        title: "CEO",
        signature_kind: nil,
        reason: nil,
        locked: false,
        reminders: 0,
        notified_at: Common.now(),
        opened_at: nil,
        signed_at: nil,
        declined_at: nil
      },
      over
    )
  end

  def signers_example do
    [
      %{role: "party", name: "Erika Muster", email: "erika@example.com", title: "CEO"},
      %{role: "owner", member_id: Common.ids().member}
    ]
  end
end

defmodule Ket.Ops.Legal.EnvelopeItem do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Legal.EnvelopeView

  OpenApiSpex.schema(%{
    title: "LegalEnvelope",
    type: :object,
    properties: EnvelopeView.properties()
  })
end

defmodule Ket.Ops.Legal.EnvelopesList do
  @moduledoc "Op `legal_envelopes.list` (22 §18)."

  alias Ket.Legal.{Documents, Envelopes}
  alias Ket.Ops.Legal.{Common, EnvelopeView}
  alias Ket.Ops.Page

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Legal.Envelope
    alias Ket.Ops.Legal.Common
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "LegalEnvelopesListInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          project_id: Common.project(),
          document_id: Common.document_id(),
          status: Common.string("only envelopes in this state", %{enum: Envelope.statuses()})
        }),
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.EnvelopeItem
    alias Ket.Ops.Page
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "LegalEnvelopesPage",
      type: :object,
      properties: %{
        envelopes: %Schema{
          type: :array,
          description: "one page of envelopes, newest first",
          items: EnvelopeItem
        },
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "legal_envelopes.list",
    summary: "List signing requests",
    description: """
    Lists the project's envelopes (a legal document sent for signature with its signers), newest first: status, dates and
    where each signer stands. Filters: document_id (id or number), status. Without pii:read the signers' names and
    emails are null. Paged with limit/after.
    """,
    permission: "legal:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/legal/envelopes"},
    risk: :read,
    toolset: :legal,
    pii_output: true,
    examples: [
      %{
        input: %{project_id: Common.ids().project, status: "sent"},
        output: %{envelopes: [EnvelopeView.example()], next: nil},
        note: "what waits for signatures"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    pid = opts[:target].project_id

    with {:ok, document} <- document(pid, input.document_id),
         filters = %{document_id: document, status: input.status},
         {:ok, {rows, next}} <- Envelopes.list(pid, filters, Page.opts(input)),
         {:ok, views} <- EnvelopeView.views(rows, opts[:mask_pii] != nil),
         do: {:ok, %{envelopes: views, next: next}}
  end

  defp document(_pid, nil), do: {:ok, nil}
  defp document(pid, ref), do: with({:ok, d} <- Documents.get(pid, ref), do: {:ok, d.id})
end

defmodule Ket.Ops.Legal.EnvelopesGet do
  @moduledoc "Op `legal_envelopes.get` (22 §18)."

  alias Ket.Legal.Envelopes
  alias Ket.Ops.Legal.{Common, EnvelopeItem, EnvelopeView}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.{Common, EnvelopeView}

    OpenApiSpex.schema(%{
      title: "LegalEnvelopesGetInput",
      type: :object,
      properties: %{project_id: Common.project(), id: EnvelopeView.envelope_id()},
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "legal_envelopes.get",
    summary: "Get a signing request",
    description:
      "Returns an envelope: its document and version, status, options, signers in order with where each stands, the " <>
        "boxes to fill, and once completed the SHA-256 of the signed PDF. Without pii:read the signers' names and emails are null.",
    permission: "legal:read",
    scope: :project,
    input: Input,
    output: EnvelopeItem,
    http: {:get, "/api/v1/projects/:project_id/legal/envelopes/:id"},
    risk: :read,
    toolset: :legal,
    pii_output: true,
    examples: [
      %{
        input: %{project_id: Common.ids().project, id: EnvelopeView.id()},
        output: EnvelopeView.example(),
        note: "who has signed"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, e} <- Envelopes.get(opts[:target].project_id, input.id),
         do: EnvelopeView.one(e, opts)
  end
end

defmodule Ket.Ops.Legal.EnvelopesTrail do
  @moduledoc "Op `legal_envelopes.trail` (22 §14.4, §18)."

  alias Ket.Legal.{Envelopes, Trail}
  alias Ket.Ops.Legal.{Common, EnvelopeView}
  alias Ket.Ops.Page

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.{Common, EnvelopeView}
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "LegalEnvelopesTrailInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{project_id: Common.project(), id: EnvelopeView.envelope_id()}),
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common
    alias Ket.Ops.Page
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "LegalEnvelopeTrail",
      type: :object,
      properties: %{
        events: %Schema{
          type: :array,
          description: "one page of steps, oldest first",
          items: %Schema{
            type: :object,
            properties: %{
              seq: Common.number("1, 2, 3…"),
              kind:
                Common.string(
                  "created, sent, notified, opened, code_verified, viewed_page, consented, signed…"
                ),
              actor: Common.string("a member, a signer (`lgs_...`) or `system`"),
              signer_id: Common.nullable("the signer it is about"),
              at: Common.at("server clock"),
              doc_sha256: Common.nullable("SHA-256 of the document they had before them"),
              browser: Common.nullable("name of the browser"),
              country: Common.nullable("country of the address, when it is known"),
              ip: Common.nullable("null without `pii:read`"),
              user_agent: Common.nullable("null without `pii:read`"),
              details: %Schema{
                type: :object,
                additionalProperties: true,
                description: "facts of the step, by its kind"
              },
              hash: Common.string("SHA-256 over the row and the hash before it")
            }
          }
        },
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "legal_envelopes.trail",
    summary: "Read the signing trail of an envelope",
    description: """
    Returns the evidence of an envelope, oldest first: every step from created to completed with its time, who did it, the
    hash of the document they saw and the hash that chains it to the step before (legal_envelopes.verify checks the
    chain). IP address and user agent need pii:read. Paged with limit/after.
    """,
    permission: "legal:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/legal/envelopes/:id/trail"},
    risk: :read,
    toolset: :legal,
    pii_output: true,
    examples: [
      %{
        input: %{project_id: Common.ids().project, id: EnvelopeView.id()},
        output: %{
          events: [
            %{
              seq: 5,
              kind: "signed",
              actor: EnvelopeView.signer(),
              signer_id: EnvelopeView.signer(),
              at: Common.now(),
              doc_sha256: EnvelopeView.sha(),
              browser: "Firefox",
              country: "DE",
              ip: "203.0.113.7",
              user_agent:
                "Mozilla/5.0 (X11; Linux x86_64; rv:140.0) Gecko/20100101 Firefox/140.0",
              details: %{"signature" => "drawn"},
              hash: EnvelopeView.sha()
            }
          ],
          next: nil
        },
        note: "one step of it"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, e} <- Envelopes.get(opts[:target].project_id, input.id),
         {:ok, {rows, next}} <- Trail.list(e.id, Page.opts(input)),
         {:ok, events} <- events(rows, opts[:mask_pii] != nil),
         do: {:ok, %{events: events, next: next}}
  end

  defp events(rows, mask?) do
    rows
    |> Enum.reduce_while({:ok, []}, fn x, {:ok, acc} ->
      case facts(x, mask?) do
        {:ok, facts} -> {:cont, {:ok, [event(x, facts) | acc]}}
        error -> {:halt, error}
      end
    end)
    |> then(fn
      {:ok, l} -> {:ok, Enum.reverse(l)}
      error -> error
    end)
  end

  defp facts(_x, true), do: {:ok, %{}}
  defp facts(x, false), do: Trail.open(x)

  defp event(x, facts) do
    x
    |> Map.take(~w(seq kind actor signer_id doc_sha256 browser country details hash)a)
    |> Map.merge(%{at: x.inserted_at, ip: facts["ip"], user_agent: facts["user_agent"]})
  end
end

defmodule Ket.Ops.Legal.EnvelopesVerify do
  @moduledoc "Op `legal_envelopes.verify` (22 §14.4, §18)."

  alias Ket.Legal.{Envelopes, Render, Trail}
  alias Ket.Ops.Legal.{Common, EnvelopeView}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.{Common, EnvelopeView}

    OpenApiSpex.schema(%{
      title: "LegalEnvelopesVerifyInput",
      type: :object,
      properties: %{project_id: Common.project(), id: EnvelopeView.envelope_id()},
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "LegalEnvelopeVerification",
      type: :object,
      properties: %{
        ok: %Schema{type: :boolean, description: "the trail and the signed PDF are as recorded"},
        events: Common.number("steps of the trail that fit, from the first one"),
        broken_at: %Schema{
          type: :integer,
          nullable: true,
          description: "seq of the first step that does not"
        },
        reason:
          Common.nullable(
            "missing: a step is gone; changed: its row was changed; client: its device facts were; end: steps after it are gone; file: the signed PDF is missing or not the recorded one; audit: see audit_log",
            %{enum: ~w(missing changed client end file audit)}
          ),
        audit_log:
          Common.nullable(
            "the hashes the completion wrote to the audit log against the trail and the signed PDF; expired: the envelope is older than the audit log keeps entries; null: not completed, or something else is broken",
            %{enum: ~w(ok differs missing expired)}
          ),
        trail_hash:
          Common.nullable("hash of the last step; the audit log has it for a completed envelope"),
        sha256: Common.nullable("SHA-256 of the signed PDF")
      }
    })
  end

  use Ket.Op,
    name: "legal_envelopes.verify",
    summary: "Check the evidence of an envelope",
    description: """
    Recomputes the hash chain of an envelope's signing trail and the SHA-256 of its signed PDF as stored. ok false names
    the first step that was changed or removed. Of a completed envelope both hashes are compared with the audit log, so a
    chain that was rewritten as a whole is found too; audit.verify checks the audit log itself.
    """,
    permission: "legal:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/legal/envelopes/:id/verify"},
    risk: :read,
    toolset: :legal,
    examples: [
      %{
        input: %{project_id: Common.ids().project, id: EnvelopeView.id()},
        output: %{
          ok: true,
          events: 12,
          broken_at: nil,
          reason: nil,
          audit_log: "ok",
          trail_hash: EnvelopeView.sha(),
          sha256: EnvelopeView.sha()
        },
        note: "nothing was changed"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, e} <- Envelopes.get(opts[:target].project_id, input.id) do
      out = %{
        broken_at: nil,
        reason: nil,
        audit_log: nil,
        trail_hash: e.trail_hash,
        sha256: e.final_sha256
      }

      case Trail.verify(e) do
        {:ok, n} ->
          {:ok, out |> Map.merge(%{ok: true, events: n}) |> Map.merge(stored(e))}

        {:broken, seq, why} ->
          {:ok, Map.merge(out, %{ok: false, events: seq - 1, broken_at: seq, reason: why})}

        error ->
          error
      end
    end
  end

  defp stored(e) do
    log = if file?(e), do: Envelopes.anchor(e), else: :file

    case log do
      :file -> %{ok: false, reason: "file"}
      nil -> %{}
      bad when bad in [:differs, :missing] -> %{ok: false, reason: "audit", audit_log: "#{bad}"}
      fine -> %{audit_log: "#{fine}"}
    end
  end

  defp file?(%{final_key: nil}), do: true

  defp file?(e) do
    case Envelopes.final_pdf(e) do
      {:ok, pdf} -> Render.sha256(pdf) == e.final_sha256
      _ -> false
    end
  end
end

defmodule Ket.Ops.Legal.EnvelopesDownload do
  @moduledoc "Op `legal_envelopes.download` (22 §18)."

  alias Ket.{Error, Repo}
  alias Ket.Legal.{Envelopes, Render, Trail}
  alias Ket.Ops.Legal.{Common, EnvelopeView}

  @ttl_s 300

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.{Common, EnvelopeView}
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "LegalEnvelopesDownloadInput",
      type: :object,
      properties: %{
        project_id: Common.project(),
        id: EnvelopeView.envelope_id(),
        file:
          Common.string(
            "signed (default): the signed PDF; certificate: the certificate file of an e-signature integration",
            %{enum: ~w(signed certificate)}
          ),
        inline: %Schema{
          type: :boolean,
          description: "return the PDF as base64 in `data` instead of a link"
        }
      },
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "LegalEnvelopeDownload",
      type: :object,
      properties: %{
        filename: Common.string("name for the saved file"),
        url: Common.nullable("the PDF, for whoever has the link until `expires_at`"),
        expires_at: Common.at_or_null("when the link stops working"),
        data: Common.nullable("base64 PDF (with inline: true)"),
        sha256: Common.string("SHA-256 of the PDF"),
        bytes: Common.number("size of the file")
      }
    })
  end

  use Ket.Op,
    name: "legal_envelopes.download",
    summary: "Download the signed PDF",
    description: """
    Returns a link to the signed PDF of a completed envelope with its certificate of completion, valid for five minutes, or
    the PDF as base64 with inline: true. It names the signers, so it needs pii:read. Every call is audited and is a step of
    the signing trail. An e-signature integration may give its certificate as a file of its own (file: certificate). The
    unsigned original comes from legal_documents.download.
    """,
    permission: "legal:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/legal/envelopes/:id/download"},
    risk: :read,
    toolset: :legal,
    pii_output: true,
    audit_read: true,
    examples: [
      %{
        input: %{project_id: Common.ids().project, id: EnvelopeView.id()},
        output: %{
          filename: "DPA-2026-0001-signed.pdf",
          url: "https://ket.example.com/api/v1/objects/eyJrIjoi…",
          expires_at: "2026-12-10T09:05:00Z",
          data: nil,
          sha256: EnvelopeView.sha(),
          bytes: 231_040
        },
        note: "a link to the signed copy"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, e} <- Envelopes.get(opts[:target].project_id, input.id),
         :ok <- allowed(opts[:mask_pii]),
         what = input.file || "signed",
         {:ok, pdf} <- pdf(e, what),
         name = "#{Envelopes.subjects([e])[e.id].number}-#{what}.pdf",
         {:ok, file} <- file(e, what, pdf, name, input.inline) do
      {:ok, _} =
        Repo.transact_write(fn ->
          row = %{
            kind: "downloaded",
            actor: actor.id || "system",
            doc_sha256: e.final_sha256,
            details: if(what == "signed", do: %{}, else: %{"file" => what})
          }

          {:ok, Trail.append(e, row)}
        end)

      {:ok, Map.merge(file, %{filename: name, sha256: Render.sha256(pdf), bytes: byte_size(pdf)})}
    end
  end

  defp allowed(nil), do: :ok

  defp allowed(_mask),
    do: {:error, Error.new(:forbidden, "the signed PDF names its signers: it needs pii:read")}

  defp pdf(e, "certificate"), do: Envelopes.certificate_pdf(e)
  defp pdf(e, _signed), do: Envelopes.final_pdf(e)

  defp key(e, "certificate"), do: e.certificate_key
  defp key(e, _signed), do: e.final_key

  defp file(_e, _what, pdf, _name, true),
    do: {:ok, %{url: nil, expires_at: nil, data: Base.encode64(pdf)}}

  defp file(e, what, _pdf, name, _inline) do
    with {:ok, url} <- Envelopes.file_url(key(e, what), @ttl_s, name) do
      expires = DateTime.utc_now() |> DateTime.add(@ttl_s) |> DateTime.truncate(:second)
      {:ok, %{url: url, expires_at: expires, data: nil}}
    end
  end
end

defmodule Ket.Ops.Legal.EnvelopesCreate do
  @moduledoc "Op `legal_envelopes.create` (22 §14.1, §18)."

  alias Ket.Legal.{Documents, Envelopes}
  alias Ket.Ops.Legal.{Common, EnvelopeItem, EnvelopeView}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.{Common, EnvelopeView}

    OpenApiSpex.schema(%{
      title: "LegalEnvelopesCreateInput",
      type: :object,
      properties:
        Map.merge(EnvelopeView.options(), %{
          project_id: Common.project(),
          document_id: Common.document_id()
        }),
      required: [:project_id, :document_id, :signers],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "legal_envelopes.create",
    summary: "Prepare a document for signature",
    description: """
    Prepares the current version of a ready (or declined) document for electronic signature, as a draft nobody hears of
    until legal_envelopes.send. signers: party people by name and email, the owner's by member_id (a signing authority of
    legal_settings; auto: true signs with their stored signature). Every signer needs a signature box: the signature tags
    of a rendered document, or fields on an uploaded PDF. A document has one open envelope at a time. provider: an
    e-signature integration signs instead of Ket. The result is a
    simple electronic signature with evidence (ESIGN, eIDAS); whether that is enough is not legal advice.
    """,
    permission: "legal:admin",
    scope: :project,
    input: Input,
    output: EnvelopeItem,
    http: {:post, "/api/v1/projects/:project_id/legal/envelopes"},
    risk: :write,
    toolset: :legal,
    undo: {:inverse, "legal_envelopes.void"},
    examples: [
      %{
        input: %{
          project_id: Common.ids().project,
          document_id: "DPA-2026-0001",
          signers: EnvelopeView.signers_example(),
          message: "Please sign by Friday."
        },
        output: EnvelopeView.example(%{status: "draft", sent_at: nil, expires_at: nil}),
        note: "the customer first, then a member"
      }
    ]

  @impl true
  # reads the PDF and asks the key service: not in the write transaction
  def prepare(actor, input, opts) do
    with {:ok, built} <- build(actor, input, opts), do: {:ok, Keyword.put(opts, :built, built)}
  end

  @impl true
  def run(actor, input, opts) do
    with {:ok, built} <-
           if(opts[:built], do: {:ok, opts[:built]}, else: build(actor, input, opts)),
         {:ok, e} <- Envelopes.insert(built),
         {:ok, view} <- EnvelopeView.one(e, opts),
         do:
           {:ok, view,
            %{document_id: [nil, e.document_id], signers: [nil, length(built.signers)]}}
  end

  defp build(actor, input, opts) do
    with :ok <- EnvelopeView.no_model_codes(actor, input),
         {:ok, d} <- Documents.get(opts[:target].project_id, input.document_id),
         do: Envelopes.build(d, EnvelopeView.attrs(input, opts), actor)
  end
end

defmodule Ket.Ops.Legal.EnvelopesUpdate do
  @moduledoc "Op `legal_envelopes.update` (22 §18)."

  alias Ket.Legal.{Documents, Envelopes}
  alias Ket.Ops.Legal.{Common, EnvelopeItem, EnvelopeView}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.{Common, EnvelopeView}

    OpenApiSpex.schema(%{
      title: "LegalEnvelopesUpdateInput",
      type: :object,
      properties:
        Map.merge(EnvelopeView.options(), %{
          project_id: Common.project(),
          id: EnvelopeView.envelope_id()
        }),
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "legal_envelopes.update",
    summary: "Change a draft envelope",
    description:
      "Changes an envelope that was not sent yet: options one by one, signers as a whole (on an uploaded PDF send " <>
        "fields with them, they name signers by position). It takes the document's current version.",
    permission: "legal:admin",
    scope: :project,
    input: Input,
    output: EnvelopeItem,
    http: {:patch, "/api/v1/projects/:project_id/legal/envelopes/:id"},
    risk: :write,
    toolset: :legal,
    idempotent: true,
    examples: [
      %{
        input: %{
          project_id: Common.ids().project,
          id: EnvelopeView.id(),
          order: "parallel",
          expiry_days: 14
        },
        output:
          EnvelopeView.example(%{
            status: "draft",
            order: "parallel",
            expiry_days: 14,
            sent_at: nil,
            expires_at: nil
          }),
        note: "everybody at once, two weeks"
      }
    ]

  @impl true
  def prepare(actor, input, opts) do
    with {:ok, built} <- build(actor, input, opts), do: {:ok, Keyword.put(opts, :built, built)}
  end

  @impl true
  def run(actor, input, opts) do
    with {:ok, built} <-
           if(opts[:built], do: {:ok, opts[:built]}, else: build(actor, input, opts)),
         {:ok, e} <- Envelopes.store(built),
         {:ok, view} <- EnvelopeView.one(e, opts) do
      changes =
        for k <-
              ~w(provider embedded return_url order message locale expiry_days reminder_days reminder_max)a,
            Map.get(built.old, k) != Map.get(e, k),
            into: %{},
            do: {k, [Map.get(built.old, k), Map.get(e, k)]}

      changes = if built.replace?, do: Map.put(changes, :signers, [nil, "changed"]), else: changes

      changes =
        if built.old.fields == e.fields,
          do: changes,
          else: Map.put(changes, :fields, [nil, length(e.fields)])

      {:ok, view, changes}
    end
  end

  defp build(actor, input, opts) do
    pid = opts[:target].project_id

    with :ok <- EnvelopeView.no_model_codes(actor, input),
         {:ok, e} <- Envelopes.get(pid, input.id),
         {:ok, d} <- Documents.get(pid, e.document_id),
         do: Envelopes.rebuild(e, d, EnvelopeView.attrs(input, opts))
  end
end

defmodule Ket.Ops.Legal.EnvelopesSend do
  @moduledoc "Op `legal_envelopes.send` (22 §14.1, §18)."

  alias Ket.Legal.Envelopes
  alias Ket.Ops.Legal.{Common, EnvelopeItem, EnvelopeView}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.{Common, EnvelopeView}

    OpenApiSpex.schema(%{
      title: "LegalEnvelopesSendInput",
      type: :object,
      properties: %{project_id: Common.project(), id: EnvelopeView.envelope_id()},
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "legal_envelopes.send",
    summary: "Send a document for signature",
    description: """
    Sends a draft envelope: the signers get their links by email, in order or all at once, and the document is
    out_for_signature with this exact version. When the last one has signed, the signed PDF with its certificate is made
    and mailed to everybody (webhook legal_document.signed). Needs an email connection or KET_SMTP_URL, and KET_PUBLIC_URL.
    With an e-signature integration as provider it goes there within seconds and the integration mails the signers; when
    it refuses, the envelope is failed with the reason in error.
    """,
    permission: "legal:admin",
    scope: :project,
    input: Input,
    output: EnvelopeItem,
    http: {:post, "/api/v1/projects/:project_id/legal/envelopes/:id/send"},
    risk: :egress,
    toolset: :legal,
    confirm: :always,
    undo: {:inverse, "legal_envelopes.void"},
    examples: [
      %{
        input: %{project_id: Common.ids().project, id: EnvelopeView.id()},
        output: EnvelopeView.example(),
        note: "the first signer is mailed"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, old} <- Envelopes.get(opts[:target].project_id, input.id),
         {:ok, e} <- Envelopes.send(old, actor),
         do: EnvelopeView.result(e, opts, old.status)
  end
end

defmodule Ket.Ops.Legal.EnvelopesSigningUrl do
  @moduledoc "Op `legal_envelopes.signing_url` (22 §15, §18): embedded signing at an e-signature integration."

  alias Ket.Legal.{Envelopes, Provider}
  alias Ket.Ops.Legal.{Common, EnvelopeView}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.{Common, EnvelopeView}

    OpenApiSpex.schema(%{
      title: "LegalEnvelopesSigningUrlInput",
      type: :object,
      properties: %{
        project_id: Common.project(),
        id: EnvelopeView.envelope_id(),
        signer_id: Common.string("the signer who signs now (`lgs_...`)")
      },
      required: [:project_id, :id, :signer_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "LegalEnvelopeSigningUrl",
      type: :object,
      properties: %{
        url: Common.string("the signing page of this signer: whoever has it can sign"),
        expires_at: Common.at_or_null("when it stops working; DocuSign's also works only once"),
        kind: Common.string("the integration's kind, e.g. `docusign`"),
        client_id:
          Common.nullable(
            "Dropbox Sign: the app's client id, its page only opens in their hellosign-embedded library"
          )
      }
    })
  end

  use Ket.Op,
    name: "legal_envelopes.signing_url",
    summary: "Get a signer's embedded signing link",
    description: """
    Returns the link where one signer of an envelope with embedded: true signs at the e-signature integration, for your
    app to open for that signer after it checked who they are. Only while the envelope is open and it is their turn. Make
    it when the signer is there: it expires. Never for agents and MCP clients.
    """,
    permission: "legal:write",
    scope: :project,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/projects/:project_id/legal/envelopes/:id/signing-url"},
    risk: :read,
    toolset: :legal,
    exposure: [:rest],
    audit_read: true,
    examples: [
      %{
        input: %{
          project_id: Common.ids().project,
          id: EnvelopeView.id(),
          signer_id: EnvelopeView.signer()
        },
        output: %{
          url: "https://demo.docusign.net/Signing/MTRedeem/v1/3b1f0c6e",
          expires_at: "2026-12-10T09:05:00Z",
          kind: "docusign",
          client_id: nil
        },
        note: "the first signer is on your page"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, e} <- Envelopes.get(opts[:target].project_id, input.id),
         do: Provider.signing_url(e, input.signer_id)
  end
end

defmodule Ket.Ops.Legal.EnvelopesRemind do
  @moduledoc "Op `legal_envelopes.remind` (22 §18)."

  alias Ket.Legal.Envelopes
  alias Ket.Ops.Legal.{Common, EnvelopeItem, EnvelopeView}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.{Common, EnvelopeView}

    OpenApiSpex.schema(%{
      title: "LegalEnvelopesRemindInput",
      type: :object,
      properties: %{
        project_id: Common.project(),
        id: EnvelopeView.envelope_id(),
        signer_id: Common.string("only this signer (`lgs_...`); default: everybody who was asked")
      },
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "legal_envelopes.remind",
    summary: "Remind the signers",
    description:
      "Mails the signers whose turn it is their link again, and lets somebody who entered too many wrong codes try " <>
        "again. Besides this, reminders go out by themselves every reminder_days. Of a completed envelope it mails the " <>
        "signed copy again and unlocks who ran out of codes.",
    permission: "legal:admin",
    scope: :project,
    input: Input,
    output: EnvelopeItem,
    http: {:post, "/api/v1/projects/:project_id/legal/envelopes/:id/remind"},
    risk: :egress,
    toolset: :legal,
    examples: [
      %{
        input: %{project_id: Common.ids().project, id: EnvelopeView.id()},
        output: EnvelopeView.example(),
        note: "the one who has not signed yet"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, e} <- Envelopes.get(opts[:target].project_id, input.id),
         {:ok, who} <- Envelopes.remind(e, input.signer_id, actor),
         {:ok, view} <- EnvelopeView.one(e, opts),
         do: {:ok, view, %{reminded: [nil, Enum.map(who, & &1.id)]}}
  end
end

defmodule Ket.Ops.Legal.EnvelopesVoid do
  @moduledoc "Op `legal_envelopes.void` (22 §18)."

  alias Ket.Legal.Envelopes
  alias Ket.Ops.Legal.{Common, EnvelopeItem, EnvelopeView}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.{Common, EnvelopeView}

    OpenApiSpex.schema(%{
      title: "LegalEnvelopesVoidInput",
      type: :object,
      properties: %{
        project_id: Common.project(),
        id: EnvelopeView.envelope_id(),
        reason: Common.string("shown to nobody but members", %{maxLength: 1000})
      },
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "legal_envelopes.void",
    summary: "Withdraw a signing request",
    description:
      "Ends an envelope that is not completed: its links stop working and whoever was asked is told by mail. The " <>
        "document is ready again and can be changed or sent anew. Its trail stays for the retention of the settings.",
    permission: "legal:admin",
    scope: :project,
    input: Input,
    output: EnvelopeItem,
    http: {:post, "/api/v1/projects/:project_id/legal/envelopes/:id/void"},
    risk: :irreversible,
    toolset: :legal,
    confirm: :always,
    undo: :irreversible,
    examples: [
      %{
        input: %{project_id: Common.ids().project, id: EnvelopeView.id(), reason: "wrong price"},
        output:
          EnvelopeView.example(%{
            status: "voided",
            closed_at: Common.now(),
            void_reason: "wrong price"
          }),
        note: "before anything is final"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, old} <- Envelopes.get(opts[:target].project_id, input.id),
         {:ok, e} <- Envelopes.void(old, input.reason, actor),
         do: EnvelopeView.result(e, opts, old.status)
  end
end

defmodule Ket.Ops.Legal.EnvelopesCountersign do
  @moduledoc "Op `legal_envelopes.countersign` (22 §14.1, §18): member sessions with step-up only."

  alias Ket.Ingest.UA
  alias Ket.Legal.{Envelopes, Signing}
  alias Ket.Ops.Legal.{Common, EnvelopeItem, EnvelopeView}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.{Common, EnvelopeView}
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "LegalEnvelopesCountersignInput",
      type: :object,
      properties:
        Map.merge(EnvelopeView.signature(), %{
          project_id: Common.project(),
          id: EnvelopeView.envelope_id(),
          kind:
            Common.string("stored: the one of legal_settings.set_signature", %{
              enum: ~w(typed drawn stored)
            }),
          consent: %Schema{
            type: :boolean,
            description: "you agree to sign electronically; must be true"
          },
          sha256: Common.string("SHA-256 of the version you read", %{pattern: "^[0-9a-f]{64}$"}),
          values: %Schema{
            type: :object,
            additionalProperties: %Schema{type: :string, maxLength: 300},
            description: "text fields that are yours, by their key"
          }
        }),
      required: [:project_id, :id, :kind, :consent],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "legal_envelopes.countersign",
    summary: "Sign an envelope as a member",
    description: """
    Signs an envelope that waits for you, a signing authority of the project, in the dashboard: typed, drawn or your
    stored signature. Only for a signed-in member who confirmed their password in the last minutes; API keys, scripts,
    agents and MCP clients are refused.
    """,
    permission: "legal:admin",
    scope: :project,
    input: Input,
    output: EnvelopeItem,
    http: {:post, "/api/v1/projects/:project_id/legal/envelopes/:id/countersign"},
    risk: :irreversible,
    toolset: :legal,
    exposure: [:rest],
    sensitive: true,
    undo: :irreversible,
    examples: [
      %{
        input: %{
          project_id: Common.ids().project,
          id: EnvelopeView.id(),
          kind: "typed",
          name: "Jo Doe",
          hand: "flow",
          consent: true
        },
        output: EnvelopeView.example(%{status: "in_progress"}),
        note: "a typed signature"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    client = %{
      ip: opts[:ip],
      user_agent: opts[:user_agent],
      browser: opts[:user_agent] && UA.parse(opts[:user_agent]).browser
    }

    params =
      input
      |> Ket.Op.params()
      |> Map.take(~w(kind name hand strokes initials consent sha256)a)
      |> Map.new(fn {k, v} -> {to_string(k), v} end)
      |> Map.put("fields", Common.json(input.values || %{}))

    with :ok <- EnvelopeView.member(actor),
         {:ok, old} <- Envelopes.get(opts[:target].project_id, input.id),
         {:ok, e} <- sign(old, actor, params, client),
         do: EnvelopeView.result(e, opts, old.status)
  end

  defp sign(e, actor, params, client) do
    case Signing.countersign(e, actor.id, params, client) do
      {:invalid, errors} -> EnvelopeView.invalid(errors)
      other -> other
    end
  end
end

defmodule Ket.Ops.Legal.EnvelopesRequest do
  @moduledoc "Op `legal_envelopes.request` (22 §18): `utils.legal.send` of scripts."

  alias Ket.Error
  alias Ket.Legal.{Documents, Envelopes, Templates}
  alias Ket.Ops.Legal.{Common, EnvelopeItem, EnvelopeView}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.{Common, EnvelopeView}

    OpenApiSpex.schema(%{
      title: "LegalEnvelopesRequestInput",
      type: :object,
      properties:
        EnvelopeView.options()
        |> Map.delete(:fields)
        |> Map.merge(%{project_id: Common.project(), document_id: Common.document_id()}),
      required: [:project_id, :document_id, :signers],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "legal_envelopes.request",
    summary: "Send a document of a pre-approved template for signature",
    description: """
    Creates and sends an envelope in one step without legal:admin, for scripts and integrations: only for documents of a
    template a member approved for it (legal_templates.update script_send: true). Input as legal_envelopes.create. Agents
    and MCP clients use create and send, which a member confirms.
    """,
    permission: "legal:write",
    scope: :project,
    input: Input,
    output: EnvelopeItem,
    http: {:post, "/api/v1/projects/:project_id/legal/envelopes/request"},
    risk: :egress,
    toolset: :legal,
    exposure: [:rest],
    undo: {:inverse, "legal_envelopes.void"},
    examples: [
      %{
        input: %{
          project_id: Common.ids().project,
          document_id: "DPA-2026-0001",
          signers: EnvelopeView.signers_example()
        },
        output: EnvelopeView.example(%{message: nil}),
        note: "a DPA a script just issued"
      }
    ]

  @impl true
  def prepare(actor, input, opts) do
    with {:ok, built} <- build(actor, input, opts), do: {:ok, Keyword.put(opts, :built, built)}
  end

  @impl true
  def run(actor, input, opts) do
    with {:ok, built} <-
           if(opts[:built], do: {:ok, opts[:built]}, else: build(actor, input, opts)),
         {:ok, e} <- Envelopes.insert(built),
         {:ok, e} <- Envelopes.send(e, actor),
         do: EnvelopeView.result(e, opts, nil)
  end

  defp build(actor, input, opts) do
    pid = opts[:target].project_id

    with {:ok, d} <- Documents.get(pid, input.document_id),
         :ok <- approved(pid, d),
         do: Envelopes.build(d, EnvelopeView.attrs(input, opts), actor)
  end

  defp approved(_pid, %{template_id: nil} = d), do: refused("#{d.number} is an uploaded PDF")

  defp approved(pid, d) do
    case Templates.get(pid, d.template_id) do
      {:ok, %{script_send: true}} -> :ok
      {:ok, t} -> refused("the template #{t.key} is not approved for sending without a member")
      error -> error
    end
  end

  defp refused(why),
    do:
      {:error,
       Error.new(
         :forbidden,
         "#{why}: a member with legal:admin turns it on with legal_templates.update script_send: true, or sends it " <>
           "with legal_envelopes.create and .send"
       )}
end
