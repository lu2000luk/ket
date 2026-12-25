defmodule Ket.Ops.Legal.FactChange do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Legal.Common
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "LegalFactChange",
    type: :object,
    properties: %{
      section: Common.string("the generated.* section, e.g. subprocessors"),
      item: Common.string("the entry, e.g. a subprocessor's category and name"),
      change: Common.string("", %{enum: ~w(added removed changed)}),
      before: %Schema{type: :object, nullable: true, additionalProperties: true},
      after: %Schema{type: :object, nullable: true, additionalProperties: true}
    }
  })

  @doc false
  def example do
    %{
      section: "subprocessors",
      item: "ai_provider: OpenAI (api.openai.com)",
      change: "added",
      before: nil,
      after: %{
        category: "ai_provider",
        name: "OpenAI",
        host: "api.openai.com",
        purpose: "AI requests",
        data: "prompts and completions",
        location: "us"
      }
    }
  end
end

defmodule Ket.Ops.Legal.DocumentItem do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Legal.Common

  OpenApiSpex.schema(%{
    title: "LegalDocument",
    type: :object,
    properties: Common.document_properties()
  })
end

defmodule Ket.Ops.Legal.DocumentVersionItem do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Legal.Common

  OpenApiSpex.schema(%{
    title: "LegalDocumentVersion",
    type: :object,
    nullable: true,
    properties: Common.version_properties()
  })
end

defmodule Ket.Ops.Legal.DocumentResult do
  @moduledoc false
  # the document and the version an Op made
  require OpenApiSpex
  alias Ket.Ops.Legal.{Common, DocumentItem, DocumentVersionItem}

  OpenApiSpex.schema(%{
    title: "LegalDocumentResult",
    type: :object,
    properties: %{
      # top level, where an undo looks for it
      id: Common.string("the document's id"),
      document: DocumentItem,
      version: DocumentVersionItem
    }
  })

  @doc false
  def view(d, v),
    do: %{id: d.id, document: Common.document_view(d), version: Common.version(v)}

  @doc false
  def example(document \\ %{}, version \\ %{}) do
    %{
      id: Common.ids().document,
      document: Common.document_example(document),
      version: version && Common.version_example(version)
    }
  end
end

defmodule Ket.Ops.Legal.DocumentsList do
  @moduledoc "Op `legal_documents.list` (22 §18)."

  alias Ket.Legal.{Documents, Publishing}
  alias Ket.Ops.Legal.Common
  alias Ket.Ops.Page

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Legal.Document
    alias Ket.Ops.Legal.Common
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "LegalDocumentsListInput",
      type: :object,
      properties:
        Map.merge(Page.search_input("number or title"), %{
          project_id: Common.project(),
          type: Common.type(),
          audience: Common.audience(),
          status:
            Common.string("archived ones are left out unless asked for", %{
              enum: Document.statuses()
            }),
          party_id: Common.party_id(),
          template_id: Common.string("template id (`lgt_...`)"),
          tag: Common.string("only documents with this tag", %{maxLength: 64})
        }),
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.DocumentItem
    alias Ket.Ops.Page
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "LegalDocumentsPage",
      type: :object,
      properties: %{documents: %Schema{type: :array, items: DocumentItem}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "legal_documents.list",
    summary: "List legal documents",
    description: """
    Lists the project's legal documents, newest first: number, type, title, party, status, dates and current version.
    Filters: type, audience, status, party_id, template_id, tag, q (number or title). Archived documents only with
    status archived. Paged with limit/after.
    """,
    permission: "legal:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/legal/documents"},
    risk: :read,
    toolset: :legal,
    examples: [
      %{
        input: %{project_id: Common.ids().project, type: "dpa", party_id: Common.ids().party},
        output: %{documents: [Common.document_example()], next: nil},
        note: "a customer's DPAs"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    pid = opts[:target].project_id
    filters = Map.take(input, [:type, :audience, :status, :party_id, :template_id, :tag])

    with {:ok, {rows, next}} <- Documents.list(pid, filters, Page.opts(input)) do
      names = Common.party_names(pid, rows)
      now = Publishing.facts(opts[:target].org_id, pid, rows)

      view = fn d ->
        Common.document(
          d,
          names[d.party_id],
          d.published_version && Publishing.stale(d, now) != []
        )
      end

      {:ok, %{documents: Enum.map(rows, view), next: next}}
    end
  end
end

defmodule Ket.Ops.Legal.DocumentsGet do
  @moduledoc "Op `legal_documents.get` (22 §18)."

  alias Ket.Legal.{Documents, Envelopes, Markdown, Publishing}
  alias Ket.Ops.Legal.Common

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "LegalDocumentsGetInput",
      type: :object,
      properties: %{
        project_id: Common.project(),
        id: Common.document_id(),
        version: Common.number("a version (default: the current one)")
      },
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Legal.Envelope
    alias Ket.Ops.Legal.{Common, DocumentItem, DocumentVersionItem, FactChange}
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "LegalDocumentDetail",
      type: :object,
      properties: %{
        document: DocumentItem,
        version: DocumentVersionItem,
        markdown: Common.nullable("the text; null for an upload or before the first render"),
        html: Common.nullable("the text as safe HTML"),
        fields: Common.fields_schema(),
        facts_changes: %Schema{
          type: :array,
          items: FactChange,
          description:
            "what the install does differently since the published version was rendered, in the parts its text prints"
        },
        envelope: %Schema{
          type: :object,
          nullable: true,
          description:
            "the newest signing request that was sent (legal_envelopes.get has its signers)",
          properties: %{
            id: Common.string("`lge_` id"),
            status: Common.string("where the signing stands", %{enum: Envelope.statuses()}),
            version: Common.number("the version it is about"),
            sent_at: Common.at_or_null("when it was sent"),
            expires_at: Common.at_or_null("when signing ends"),
            completed_at: Common.at_or_null("when everybody had signed"),
            sha256: Common.nullable("SHA-256 of the signed PDF")
          }
        },
        masked: %Schema{
          type: :boolean,
          description: "the party's people are replaced by ••• : the caller lacks `pii:read`"
        }
      }
    })
  end

  use Ket.Op,
    name: "legal_documents.get",
    summary: "Get a legal document",
    description: """
    Returns a legal document with one version of it (the current one by default): its text as Markdown and safe HTML,
    the SHA-256 of its PDF, the boxes of its signature tags and its newest signing request. version is null before the
    first render (legal_documents.render). facts_changes lists what the install does differently since the published
    version was rendered. Without pii:read the names and emails of the party's people read as •••. The PDF itself
    comes from legal_documents.download.
    """,
    permission: "legal:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/legal/documents/:id"},
    risk: :read,
    toolset: :legal,
    pii_output: true,
    examples: [
      %{
        input: %{project_id: Common.ids().project, id: Common.ids().document},
        output: %{
          document: Common.document_example(),
          version: Common.version_example(),
          markdown: "# Data Processing Agreement\n\nBetween Acme Ltd and Example GmbH…",
          html: "<h1>Data Processing Agreement</h1>\n<p>Between Acme Ltd and Example GmbH…</p>\n",
          fields: [Common.field_example()],
          facts_changes: [],
          envelope: nil,
          masked: false
        },
        note: "its current version"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    mask? = opts[:mask_pii] != nil

    with {:ok, d} <- Documents.get(opts[:target].project_id, input.id),
         {:ok, v} <- version(d, input.version) do
      md = v && Documents.markdown(v, mask?)
      stale = Publishing.stale(d, Publishing.facts(opts[:target].org_id, d.project_id, [d]))
      names = Common.party_names(d.project_id, [d])

      {:ok,
       %{
         document: Common.document(d, names[d.party_id], d.published_version && stale != []),
         version: Common.version(v),
         markdown: md,
         html: md && md |> Markdown.blocks() |> Markdown.html(),
         fields: if(v, do: v.fields, else: []),
         facts_changes: stale,
         envelope: envelope(d),
         masked: mask? and v != nil and Documents.personal?(v)
       }}
    end
  end

  defp envelope(d) do
    if e = Envelopes.latest(d.id) do
      e
      |> Map.take(~w(id status sent_at expires_at completed_at)a)
      |> Map.merge(%{version: Envelopes.subjects([e])[e.id].version, sha256: e.final_sha256})
    end
  end

  defp version(%{current_version: 0}, nil), do: {:ok, nil}
  defp version(d, n), do: Documents.version(d, n)
end

defmodule Ket.Ops.Legal.DocumentsVersions do
  @moduledoc "Op `legal_documents.versions` (22 §18)."

  alias Ket.Legal.Documents
  alias Ket.Ops.Legal.Common
  alias Ket.Ops.Page

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "LegalDocumentsVersionsInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{project_id: Common.project(), id: Common.document_id()}),
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.DocumentVersionItem
    alias Ket.Ops.Page
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "LegalDocumentVersionsPage",
      type: :object,
      properties: %{
        versions: %Schema{type: :array, items: DocumentVersionItem},
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "legal_documents.versions",
    summary: "List a legal document's versions",
    description:
      "Lists the immutable versions of a legal document, newest first: template version, locale, note, author, page " <>
        "count and the SHA-256 of each PDF. Paged with limit/after.",
    permission: "legal:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/legal/documents/:id/versions"},
    risk: :read,
    toolset: :legal,
    examples: [
      %{
        input: %{project_id: Common.ids().project, id: Common.ids().document},
        output: %{versions: [Common.version_example()], next: nil},
        note: "every render"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, d} <- Documents.get(opts[:target].project_id, input.id),
         {:ok, {rows, next}} <- Documents.versions(d, limit: input.limit, after: input.after),
         do: {:ok, %{versions: Enum.map(rows, &Common.version/1), next: next}}
  end
end

defmodule Ket.Ops.Legal.DocumentsDiff do
  @moduledoc "Op `legal_documents.diff` (22 §18)."

  alias Ket.Legal.{Documents, Facts}
  alias Ket.Ops.Legal.{Common, FactChange}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "LegalDocumentsDiffInput",
      type: :object,
      properties: %{
        project_id: Common.project(),
        id: Common.document_id(),
        from: Common.number("version to compare from (default: the one before `to`)"),
        to: Common.number("version to compare to (default: the current one)")
      },
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.{Common, FactChange}
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "LegalDocumentDiff",
      type: :object,
      properties:
        Map.merge(Common.diff_properties(), %{
          from: Common.number(""),
          to: Common.number(""),
          facts: %Schema{
            type: :array,
            items: FactChange,
            description: "what changed in the install's facts between the two"
          }
        })
    })
  end

  use Ket.Op,
    name: "legal_documents.diff",
    summary: "Compare two versions of a legal document",
    description:
      "Line diff of a legal document's text between two versions (default: the current one against the one before), as " <>
        "unified hunks with three lines of context, plus what changed in the facts they were rendered from. Without " <>
        "pii:read the party's people read as •••.",
    permission: "legal:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/legal/documents/:id/diff"},
    risk: :read,
    toolset: :legal,
    pii_output: true,
    examples: [
      %{
        input: %{project_id: Common.ids().project, id: Common.ids().document, from: 1, to: 2},
        output:
          Map.merge(Common.diff_example(), %{from: 1, to: 2, facts: [FactChange.example()]}),
        note: "what the second render changed"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    mask? = opts[:mask_pii] != nil

    with {:ok, d} <- Documents.get(opts[:target].project_id, input.id),
         {:ok, new} <- Documents.version(d, input.to),
         {:ok, old} <- old(d, input.from || new.version - 1) do
      {:ok,
       old
       |> then(&(&1 && Documents.markdown(&1, mask?)))
       |> Common.diff(Documents.markdown(new, mask?))
       |> Map.merge(%{
         from: input.from || new.version - 1,
         to: new.version,
         facts: if(old, do: Facts.diff(old.facts, new.facts || %{}), else: [])
       })}
    end
  end

  # nothing came before version 1
  defp old(_d, n) when n < 1, do: {:ok, nil}
  defp old(d, n), do: Documents.version(d, n)
end

defmodule Ket.Ops.Legal.DocumentsDownload do
  @moduledoc "Op `legal_documents.download` (22 §18)."

  alias Ket.{Error, Storage}
  alias Ket.Legal.Documents
  alias Ket.Ops.Legal.Common

  @ttl_s 300

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "LegalDocumentsDownloadInput",
      type: :object,
      properties: %{
        project_id: Common.project(),
        id: Common.document_id(),
        version: Common.number("a version (default: the current one)"),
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
      title: "LegalDocumentDownload",
      type: :object,
      properties: %{
        filename: Common.string(""),
        url: Common.nullable("the PDF, for whoever has the link until `expires_at`"),
        expires_at: Common.at_or_null(""),
        data: Common.nullable("base64 PDF (with inline: true)"),
        sha256: Common.string("SHA-256 of the PDF"),
        bytes: Common.number("")
      }
    })
  end

  use Ket.Op,
    name: "legal_documents.download",
    summary: "Download a legal document's PDF",
    description: """
    Returns a link to the PDF of a legal document version, valid for five minutes, or the PDF as base64 with inline:
    true. The file has exactly the returned sha256. A document that names people of the party, or an uploaded PDF, needs
    pii:read. Every call is audited, and so is each use of the link.
    """,
    permission: "legal:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/legal/documents/:id/download"},
    risk: :read,
    toolset: :legal,
    pii_output: true,
    audit_read: true,
    examples: [
      %{
        input: %{project_id: Common.ids().project, id: "DPA-2026-0001"},
        output: %{
          filename: "DPA-2026-0001-v1.pdf",
          url: "https://ket.example.com/api/v1/objects/eyJrIjoi…",
          expires_at: "2026-12-10T09:05:00Z",
          data: nil,
          sha256: Common.version_example().sha256,
          bytes: 184_320
        },
        note: "a link to the current version"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, d} <- Documents.get(opts[:target].project_id, input.id),
         {:ok, v} <- Documents.version(d, input.version),
         :ok <- allowed(d, v, opts[:mask_pii]),
         name = "#{d.number}-v#{v.version}.pdf",
         {:ok, file} <- file(v, name, input.inline) do
      {:ok, Map.merge(file, %{filename: name, sha256: v.sha256, bytes: v.bytes})}
    end
  end

  defp allowed(_d, _v, nil), do: :ok

  defp allowed(d, v, _mask) do
    if Documents.personal?(v),
      do:
        {:error,
         Error.new(
           :forbidden,
           "the PDF of #{d.number} holds personal data of the party: it needs pii:read"
         )},
      else: :ok
  end

  defp file(v, _name, true) do
    with {:ok, pdf} <- Documents.pdf(v),
         do: {:ok, %{url: nil, expires_at: nil, data: Base.encode64(pdf)}}
  end

  defp file(v, name, _inline) do
    with {:ok, url} <- Storage.presign_get(v.pdf_key, @ttl_s, filename: name) do
      expires = DateTime.utc_now() |> DateTime.add(@ttl_s) |> DateTime.truncate(:second)
      {:ok, %{url: url, expires_at: expires, data: nil}}
    end
  end
end

defmodule Ket.Ops.Legal.DocumentsCreate do
  @moduledoc "Op `legal_documents.create` (22 §18)."

  alias Ket.Error
  alias Ket.Legal.{Documents, Parties, Templates}
  alias Ket.Ops.Legal.{Common, DocumentResult}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "LegalDocumentsCreateInput",
      type: :object,
      properties: %{
        project_id: Common.project(),
        template: Common.template_id(),
        party_id: Common.party_id(),
        party: %Schema{
          type: :object,
          description: "a new counterparty, stored with the document (instead of party_id)",
          properties: Common.party_fields(false),
          required: [:legal_name],
          additionalProperties: false
        },
        vars: Common.vars(),
        title: Common.string("default: the template's title", %{maxLength: 300}),
        locale: Common.locale(),
        effective_at: Common.date("the day it takes effect"),
        expires_at: Common.date("the day it ends"),
        renewal_days: %Schema{
          type: :integer,
          minimum: 1,
          maximum: 365,
          description: "send legal_document.expiring this many days before expires_at"
        },
        tags: Common.tags(),
        env_id:
          Common.env(
            "the environment whose facts and deployed repo template it uses; default: the first production one"
          ),
        render: %Schema{
          type: :boolean,
          description: "also render version 1, so it is ready at once (default false: a draft)"
        }
      },
      required: [:project_id, :template],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "legal_documents.create",
    summary: "Issue a legal document",
    description: """
    Issues a document from the current version of a legal template: a DPA, BAA or custom agreement for a customer
    (party_id, or party for a new one), a record or a policy (no party). vars fills the template's own variables;
    company facts come from legal_settings, generated.* from the environment. It gets a number (DPA-2026-0001) and stays a
    draft until rendered: legal_documents.render, or render: true here, which fails naming every empty variable the text
    prints. Nothing is sent or published. Built-in templates are starting points, not legal advice.
    """,
    permission: "legal:write",
    scope: :project,
    input: Input,
    output: DocumentResult,
    http: {:post, "/api/v1/projects/:project_id/legal/documents"},
    risk: :write,
    toolset: :legal,
    undo: {:inverse, "legal_documents.archive"},
    examples: [
      %{
        input: %{
          project_id: Common.ids().project,
          template: "ket-dpa",
          party_id: Common.ids().party,
          vars: %{"services" => "the Example service"},
          effective_at: "2026-12-10",
          tags: ["2026"],
          render: true
        },
        output: DocumentResult.example(),
        note: "a DPA for a customer, ready to download"
      },
      %{
        input: %{project_id: Common.ids().project, template: "ket-privacy-policy"},
        output:
          DocumentResult.example(
            %{
              number: "PRIV-2026-0001",
              type: "privacy_policy",
              audience: "public",
              title: "Privacy Policy",
              status: "draft",
              party_id: nil,
              party_name: nil,
              vars: %{},
              tags: [],
              current_version: 0,
              effective_at: nil
            },
            nil
          ),
        note: "a privacy policy draft"
      }
    ]

  @impl true
  # rendering takes seconds: it runs before the write transaction
  def prepare(actor, input, opts) do
    with {:ok, made} <- make(actor, input, opts[:target]),
         do: {:ok, Keyword.put(opts, :made, made)}
  end

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]

    with {:ok, made} <- if(opts[:made], do: {:ok, opts[:made]}, else: make(actor, input, target)),
         do: Documents.or_discard(made.built, fn -> insert(actor, input, made) end)
  end

  defp insert(actor, input, made) do
    with {:ok, _} <- if(made.new_party, do: Parties.insert(made.new_party), else: {:ok, nil}),
         {:ok, d} <- Documents.insert(made.document),
         {:ok, {d, v}} <- version(d, made.built, %{by: actor.id}) do
      changes = %{
        number: [nil, d.number],
        template: [nil, input.template],
        party_id: [nil, d.party_id]
      }

      {:ok, DocumentResult.view(d, v), changes}
    end
  end

  defp version(d, nil, _meta), do: {:ok, {d, nil}}
  defp version(d, built, meta), do: Documents.add_version(d, built, meta)

  defp make(actor, input, target) do
    pid = target.project_id

    with {:ok, party, new} <- party(pid, input, actor.id),
         {:ok, t} <- Templates.get(pid, input.template),
         {:ok, env} <- Common.env_for(actor, pid, input.env_id),
         attrs = %{
           template: t,
           env: env,
           party: party,
           vars: input.vars,
           title: input.title,
           locale: input.locale,
           effective_at: Common.date_in(input.effective_at),
           expires_at: Common.date_in(input.expires_at),
           renewal_days: input.renewal_days,
           tags: input.tags
         },
         {:ok, d} <- Documents.new(pid, attrs, actor.id),
         {:ok, built} <- if(input.render, do: Documents.build(d, target, party), else: {:ok, nil}),
         do: {:ok, %{document: d, built: built, new_party: new}}
  end

  defp party(_pid, %{party_id: id, party: %{}}, _by) when id != nil,
    do: {:error, Error.new(:invalid_input, "pass party_id or party, not both")}

  defp party(_pid, %{party_id: nil, party: nil}, _by), do: {:ok, nil, nil}

  defp party(pid, %{party_id: nil, party: attrs}, by) do
    attrs = Map.reject(attrs, fn {_, v} -> is_nil(v) end)
    with {:ok, p} <- Parties.new(pid, attrs, by), do: {:ok, p, p}
  end

  defp party(pid, %{party_id: id}, _by),
    do: with({:ok, p} <- Parties.get(pid, id), do: {:ok, p, nil})
end

defmodule Ket.Ops.Legal.DocumentsUpdate do
  @moduledoc "Op `legal_documents.update` (22 §18)."

  alias Ket.{Error, Op}
  alias Ket.Legal.{Documents, Parties}
  alias Ket.Ops.Legal.{Common, DocumentItem}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "LegalDocumentsUpdateInput",
      type: :object,
      properties: %{
        project_id: Common.project(),
        id: Common.document_id(),
        title: Common.string("", %{maxLength: 300}),
        party_id: Common.party_id(),
        vars: %Schema{
          Common.vars()
          | description: "merged over the stored ones; null removes one"
        },
        locale: Common.locale(),
        effective_at: Common.date("null clears it"),
        expires_at: Common.date("null clears it"),
        renewal_days: %Schema{
          type: :integer,
          minimum: 1,
          maximum: 365,
          nullable: true,
          description: "reminder before expires_at; null turns it off"
        },
        tags: Common.tags(),
        update_template: %Schema{
          type: :boolean,
          description: "issue it from the current version of its template"
        }
      },
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "legal_documents.update",
    summary: "Change a legal document",
    description: """
    Changes a document that is draft, ready or published: title, party, vars (merged), locale, dates, reminder, tags, or
    update_template to move it to the template's current version (compare with legal_templates.diff). A change that
    touches the text makes it a draft again: render it to get the next version. Earlier versions stay, and a
    published document's address keeps showing the published version.
    """,
    permission: "legal:write",
    scope: :project,
    input: Input,
    output: DocumentItem,
    http: {:patch, "/api/v1/projects/:project_id/legal/documents/:id"},
    risk: :write,
    toolset: :legal,
    idempotent: true,
    examples: [
      %{
        input: %{
          project_id: Common.ids().project,
          id: Common.ids().document,
          expires_at: "2027-12-10",
          renewal_days: 60
        },
        output:
          Common.document_example(%{status: "draft", expires_at: "2027-12-10", renewal_days: 60}),
        note: "end date with a reminder"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    pid = opts[:target].project_id

    attrs =
      input
      |> Op.params()
      |> Map.take([:title, :party_id, :vars, :locale, :renewal_days, :tags, :update_template])
      |> put_date(:effective_at, input.effective_at)
      |> put_date(:expires_at, input.expires_at)
      |> Map.merge(Op.nulls(opts, [:effective_at, :expires_at, :renewal_days]))

    with {:ok, d} <- Documents.get(pid, input.id),
         :ok <- party(d, input.party_id),
         {:ok, new} <- Documents.update(d, attrs) do
      changes =
        for k <-
              ~w(title party_id locale effective_at expires_at renewal_days tags template_version status)a,
            Map.get(d, k) != Map.get(new, k),
            into: %{},
            do: {k, [Map.get(d, k), Map.get(new, k)]}

      changes =
        if d.vars == new.vars,
          do: changes,
          else: Map.put(changes, :vars, [Map.keys(d.vars), Map.keys(new.vars)])

      {:ok, Common.document_view(new), changes}
    end
  end

  defp put_date(attrs, _k, nil), do: attrs
  defp put_date(attrs, k, v), do: Map.put(attrs, k, Common.date_in(v))

  defp party(_d, nil), do: :ok

  defp party(%{audience: "customer"} = d, id),
    do: with({:ok, _} <- Parties.get(d.project_id, id), do: :ok)

  defp party(d, _id),
    do:
      {:error,
       Error.new(:invalid_input, "#{d.number} has the audience #{d.audience}: it has no party")}
end

defmodule Ket.Ops.Legal.DocumentsRender do
  @moduledoc "Op `legal_documents.render` (22 §18)."

  alias Ket.Legal.Documents
  alias Ket.Ops.Legal.{Common, DocumentResult}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "LegalDocumentsRenderInput",
      type: :object,
      properties: %{
        project_id: Common.project(),
        id: Common.document_id(),
        note: Common.string("what changed, for the version list", %{maxLength: 500})
      },
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "legal_documents.render",
    summary: "Render the next version of a legal document",
    description: """
    Fills the document's template with the current company facts, party, vars and the environment's facts, lays out the
    PDF and stores both as the next immutable version; the document becomes ready. Fails without storing anything when the
    text prints an empty variable (details.missing names them and where to fill them) or uses a character no font has.
    """,
    permission: "legal:write",
    scope: :project,
    input: Input,
    output: DocumentResult,
    http: {:post, "/api/v1/projects/:project_id/legal/documents/:id/render"},
    risk: :write,
    toolset: :legal,
    examples: [
      %{
        input: %{project_id: Common.ids().project, id: "DPA-2026-0001", note: "New address"},
        output: DocumentResult.example(%{current_version: 2}, %{version: 2, note: "New address"}),
        note: "version 2"
      }
    ]

  @impl true
  def prepare(_actor, input, opts) do
    with {:ok, d} <- Documents.get(opts[:target].project_id, input.id),
         {:ok, built} <- Documents.build(d, opts[:target]),
         do: {:ok, Keyword.put(opts, :built, built)}
  end

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]
    meta = %{note: input.note, by: actor.id}

    with {:ok, d} <- Documents.get(target.project_id, input.id),
         {:ok, built} <-
           if(opts[:built], do: {:ok, opts[:built]}, else: Documents.build(d, target)),
         {:ok, {new, v}} <-
           Documents.or_discard(built, fn -> Documents.add_version(d, built, meta) end) do
      {:ok, DocumentResult.view(new, v),
       %{version: [d.current_version, v.version], sha256: [nil, v.sha256]}}
    end
  end
end

defmodule Ket.Ops.Legal.DocumentsCreateFromPdf do
  @moduledoc "Op `legal_documents.create_from_pdf` (22 §14.6, §18)."

  alias Ket.Error
  alias Ket.Legal.{Documents, Parties}
  alias Ket.Ops.Legal.{Common, DocumentResult}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "LegalDocumentsCreateFromPdfInput",
      type: :object,
      properties: %{
        project_id: Common.project(),
        pdf: Common.string("the PDF, base64 (default limit 25 MiB: KET_LEGAL_PDF_MAX_MB)"),
        title: Common.string("", %{minLength: 1, maxLength: 300}),
        type: Common.type(),
        party_id: Common.party_id(),
        effective_at: Common.date(""),
        expires_at: Common.date(""),
        renewal_days: %Schema{type: :integer, minimum: 1, maximum: 365},
        tags: Common.tags()
      },
      required: [:project_id, :pdf, :title, :party_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "legal_documents.create_from_pdf",
    summary: "Add a legal document from a PDF",
    description: """
    Stores an agreement drafted elsewhere as a legal document of a party, ready at once: the PDF is its version 1,
    encrypted like rendered ones and kept byte for byte (sha256). Password-protected PDFs are refused: signatures cannot
    be placed on them. It has no template, text or variables, so it cannot be rendered again.
    """,
    permission: "legal:write",
    scope: :project,
    input: Input,
    output: DocumentResult,
    http: {:post, "/api/v1/projects/:project_id/legal/documents/from-pdf"},
    risk: :write,
    toolset: :legal,
    undo: {:inverse, "legal_documents.archive"},
    examples: [
      %{
        input: %{
          project_id: Common.ids().project,
          pdf: "JVBERi0xLjcK…",
          title: "Order form Q1",
          party_id: Common.ids().party
        },
        output:
          DocumentResult.example(
            %{
              number: "DOC-2026-0001",
              type: "custom",
              title: "Order form Q1",
              env_id: nil,
              template_id: nil,
              template_version: nil,
              locale: nil,
              vars: %{},
              tags: [],
              effective_at: nil
            },
            %{source: "uploaded", template_version: nil, locale: nil, pages: nil}
          ),
        note: "a signed order form"
      }
    ]

  @impl true
  # up to 25 MiB to decode, seal and upload: not in the write transaction
  def prepare(actor, input, opts) do
    with {:ok, made} <- make(actor, input, opts[:target]),
         do: {:ok, Keyword.put(opts, :made, made)}
  end

  @impl true
  def run(actor, input, opts) do
    with {:ok, {d, built}} <-
           if(opts[:made], do: {:ok, opts[:made]}, else: make(actor, input, opts[:target])),
         do: Documents.or_discard(built, fn -> insert(actor, d, built) end)
  end

  defp insert(actor, d, built) do
    with {:ok, d} <- Documents.insert(d),
         {:ok, {d, v}} <- Documents.add_version(d, built, %{by: actor.id}) do
      {:ok, DocumentResult.view(d, v),
       %{number: [nil, d.number], party_id: [nil, d.party_id], sha256: [nil, v.sha256]}}
    end
  end

  defp make(actor, input, target) do
    pid = target.project_id

    with {:ok, pdf} <- decode(input.pdf),
         {:ok, built} <- Documents.upload(pdf),
         {:ok, p} <- Parties.get(pid, input.party_id),
         {:ok, d} <-
           Documents.new_upload(
             pid,
             %{
               title: input.title,
               type: input.type,
               party_id: p.id,
               effective_at: Common.date_in(input.effective_at),
               expires_at: Common.date_in(input.expires_at),
               renewal_days: input.renewal_days,
               tags: input.tags || []
             },
             actor.id
           ),
         {:ok, built} <- Documents.store(built, d, target.org_id),
         do: {:ok, {d, built}}
  end

  defp decode(b64) do
    case Base.decode64(b64, ignore: :whitespace) do
      {:ok, bin} -> {:ok, bin}
      :error -> {:error, Error.new(:invalid_input, "pdf is not base64")}
    end
  end
end

defmodule Ket.Ops.Legal.DocumentsArchive do
  @moduledoc "Op `legal_documents.archive` (22 §18)."

  alias Ket.Legal.Documents
  alias Ket.Ops.Legal.{Common, DocumentItem}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "LegalDocumentsArchiveInput",
      type: :object,
      properties: %{project_id: Common.project(), id: Common.document_id()},
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "legal_documents.archive",
    summary: "Archive a legal document",
    description:
      "Takes a legal document out of the lists and stops its reminder. Its versions and PDFs are kept and can still be " <>
        "read and downloaded. Refused while it is out for signature or public (legal_documents.unpublish).",
    permission: "legal:write",
    scope: :project,
    input: Input,
    output: DocumentItem,
    http: {:post, "/api/v1/projects/:project_id/legal/documents/:id/archive"},
    risk: :write,
    toolset: :legal,
    idempotent: true,
    examples: [
      %{
        input: %{project_id: Common.ids().project, id: "DPA-2026-0001"},
        output: Common.document_example(%{status: "archived"}),
        note: "no longer in use"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, d} <- Documents.get(opts[:target].project_id, input.id),
         {:ok, new} <- Documents.archive(d),
         do: {:ok, Common.document_view(new), %{status: [d.status, new.status]}}
  end
end
