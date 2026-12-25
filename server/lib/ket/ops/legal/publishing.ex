defmodule Ket.Ops.Legal.DocumentsPublish do
  @moduledoc "Op `legal_documents.publish` (22 §13.4, §18)."

  alias Ket.{Authz, Error}
  alias Ket.Legal.{Documents, Publishing}
  alias Ket.Ops.Legal.Common

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "LegalDocumentsPublishInput",
      type: :object,
      properties: %{
        project_id: Common.project(),
        id: Common.document_id(),
        slug:
          Common.string(
            "the last part of the address (default: the one it had, else privacy, cookies, terms, subprocessors, ropa); " <>
              "documents with the same slug and another locale are the languages of one page",
            %{maxLength: 80}
          ),
        note: Common.string("what changed, for the public changelog", %{maxLength: 500}),
        reprompt: %Schema{
          type: :boolean,
          description:
            "privacy and cookie policies: ask every visitor for consent again (sets the cookie banner's policy_version). " <>
              "Leave false for a change of wording"
        },
        set_banner_link: %Schema{
          type: :boolean,
          description:
            "privacy and cookie policies: link the banner to this address (default true)"
        },
        env_ids: %Schema{
          type: :array,
          maxItems: 50,
          items: %Schema{type: :string},
          description: "environments (id or slug) whose banner changes; default: the document's"
        }
      },
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.{Common, DocumentItem, DocumentVersionItem}
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "LegalDocumentPublished",
      type: :object,
      properties: %{
        id: Common.string("the document's id"),
        document: DocumentItem,
        version: DocumentVersionItem,
        url: Common.string("the public address"),
        banner_env_ids: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "environments whose cookie banner changed"
        },
        warning: Common.nullable("something to do next, e.g. customers were not told of a change")
      }
    })
  end

  use Ket.Op,
    name: "legal_documents.publish",
    summary: "Publish a legal document",
    description: """
    Puts the current version of a policy or record at its public address /p/v1/legal/<org>/<project>/<slug>: a page
    without JavaScript, plus .md, .json and .pdf. Versions published before stay readable under /v/<n> and in the
    changelog. The document must be rendered (status ready). For a privacy or cookie policy, reprompt: true asks visitors
    for consent again. A sub-processor document whose list changed is better published with
    subprocessors.publish_notice, which also tells the customers.
    """,
    permission: "legal:admin",
    scope: :project,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/projects/:project_id/legal/documents/:id/publish"},
    risk: :write,
    confirm: :always,
    toolset: :legal,
    undo: {:inverse, "legal_documents.unpublish"},
    examples: [
      %{
        input: %{project_id: Common.ids().project, id: "PRIV-2026-0001", reprompt: true},
        output: %{
          id: Common.ids().document,
          document: Common.policy_example(),
          version: Common.version_example(%{published_at: Common.now()}),
          url: "https://ket.example.com/p/v1/legal/acme/app/privacy",
          banner_env_ids: [Common.ids().env],
          warning: nil
        },
        note: "the privacy policy, and ask visitors again"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]
    banner? = Authz.can?(actor, "compliance:admin", target)

    attrs = %{
      slug: input.slug,
      note: input.note,
      reprompt: input.reprompt == true,
      banner_link: if(is_nil(input.set_banner_link), do: banner?, else: input.set_banner_link),
      env_ids: input.env_ids
    }

    with :ok <- allowed(attrs, banner?),
         {:ok, d} <- Documents.get(target.project_id, input.id),
         warning = Common.unannounced(d),
         {:ok, {new, v, envs}} <- Publishing.publish(d, attrs, {target.org_id, actor}) do
      {:ok,
       %{
         id: new.id,
         document: Common.document_view(new),
         version: Common.version(v),
         url: Publishing.url(new),
         banner_env_ids: envs,
         warning: warning
       },
       %{
         published_version: [d.published_version, v.version],
         slug: [d.slug, new.slug],
         reprompt: [nil, attrs.reprompt],
         banner_env_ids: [nil, envs]
       }}
    end
  end

  defp allowed(%{reprompt: r, banner_link: l}, false) when r or l,
    do:
      {:error,
       Error.new(
         :forbidden,
         "reprompt and set_banner_link change the cookie banner, which needs compliance:admin: leave both out",
         %{permission: "compliance:admin"}
       )}

  defp allowed(_attrs, _banner?), do: :ok
end

defmodule Ket.Ops.Legal.DocumentsUnpublish do
  @moduledoc "Op `legal_documents.unpublish` (22 §13.4, §18)."

  alias Ket.Legal.{Documents, Publishing}
  alias Ket.Ops.Legal.{Common, DocumentItem}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "LegalDocumentsUnpublishInput",
      type: :object,
      properties: %{project_id: Common.project(), id: Common.document_id()},
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "legal_documents.unpublish",
    summary: "Take a published legal document down",
    description:
      "Removes a document from its public address: the page, its files and every earlier version answer 404 until it is " <>
        "published again. The versions stay in Ket. A link the cookie banner has to it is not removed: change it with " <>
        "consent_configs.update.",
    permission: "legal:admin",
    scope: :project,
    input: Input,
    output: DocumentItem,
    http: {:post, "/api/v1/projects/:project_id/legal/documents/:id/unpublish"},
    risk: :write,
    toolset: :legal,
    examples: [
      %{
        input: %{project_id: Common.ids().project, id: "PRIV-2026-0001"},
        output:
          Common.policy_example(%{
            status: "ready",
            published_version: nil,
            published_at: nil,
            public_url: nil
          }),
        note: "the page answers 404"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, d} <- Documents.get(opts[:target].project_id, input.id),
         {:ok, new} <- Publishing.unpublish(d),
         do: {:ok, Common.document_view(new), %{published_version: [d.published_version, nil]}}
  end
end

defmodule Ket.Ops.Legal.DocumentsVoid do
  @moduledoc "Op `legal_documents.void` (22 §18)."

  alias Ket.Legal.{Documents, Publishing}
  alias Ket.Ops.Legal.{Common, DocumentItem}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "LegalDocumentsVoidInput",
      type: :object,
      properties: %{
        project_id: Common.project(),
        id: Common.document_id(),
        reason: Common.string("why, kept with the document", %{minLength: 1, maxLength: 1000})
      },
      required: [:project_id, :id, :reason],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "legal_documents.void",
    summary: "Void a legal document",
    description:
      "Marks a document void with a reason: it can no longer change, be published or count as an agreement (its party " <>
        "gets no sub-processor notices for it). Text and PDF stay readable. Cannot be undone; take a published one down " <>
        "first with legal_documents.unpublish.",
    permission: "legal:admin",
    scope: :project,
    input: Input,
    output: DocumentItem,
    http: {:post, "/api/v1/projects/:project_id/legal/documents/:id/void"},
    risk: :destructive,
    confirm: :always,
    toolset: :legal,
    undo: :irreversible,
    examples: [
      %{
        input: %{
          project_id: Common.ids().project,
          id: "DPA-2026-0001",
          reason: "Issued to the wrong company"
        },
        output:
          Common.document_example(%{status: "void", void_reason: "Issued to the wrong company"}),
        note: "an agreement issued by mistake"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, d} <- Documents.get(opts[:target].project_id, input.id),
         {:ok, new} <- Publishing.void(d, String.trim(input.reason)),
         do:
           {:ok, Common.document_view(new),
            %{status: [d.status, "void"], void_reason: [nil, new.void_reason]}}
  end
end

defmodule Ket.Ops.Legal.DocumentsPublicUrl do
  @moduledoc "Op `legal_documents.public_url` (22 §13.4, §18)."

  alias Ket.Error
  alias Ket.Legal.{Documents, Publishing}
  alias Ket.Ops.Legal.Common

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "LegalDocumentsPublicUrlInput",
      type: :object,
      properties: %{project_id: Common.project(), id: Common.document_id()},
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
      title: "LegalDocumentPublicUrl",
      type: :object,
      properties: %{
        url: Common.string("the page; it always shows the published version"),
        version_url: Common.string("the page of exactly this version"),
        markdown_url: Common.string(""),
        json_url: Common.string("text, HTML, versions and changes, readable from any site"),
        pdf_url: Common.string(""),
        subscribe_url: Common.nullable("sub-processor documents: the sign-up for change notices"),
        languages: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{locale: Common.string(""), url: Common.string("")}
          }
        },
        snippets: %Schema{
          type: :object,
          description: "code for a site that shows the document itself",
          properties: %{
            link: Common.string(""),
            iframe: Common.string(""),
            fetch: Common.string("")
          }
        }
      }
    })
  end

  @base "https://ket.example.com/p/v1/legal/acme/app/subprocessors"

  use Ket.Op,
    name: "legal_documents.public_url",
    summary: "Get the public addresses of a legal document",
    description:
      "Returns where a published document is served: the page, the exact version, Markdown, JSON and PDF, its languages, " <>
        "and snippets for a site that embeds it. Fails for a document that is not published.",
    permission: "legal:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/legal/documents/:id/public-url"},
    risk: :read,
    toolset: :legal,
    examples: [
      %{
        input: %{project_id: Common.ids().project, id: "SUB-2026-0001"},
        output: %{
          url: @base,
          version_url: @base <> "/v/2",
          markdown_url: @base <> ".md",
          json_url: @base <> ".json",
          pdf_url: @base <> ".pdf",
          subscribe_url: @base <> "/subscribe",
          languages: [%{locale: "en", url: @base <> "?lang=en"}],
          snippets: %{
            link: ~s(<a href="#{@base}">Sub-processors</a>),
            iframe:
              ~s(<iframe src="#{@base}" title="Sub-processors" style="width:100%;height:80vh;border:0"></iframe>),
            fetch: ~s|const { html } = await (await fetch("#{@base}.json")).json();|
          }
        },
        note: "the sub-processor list"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, d} <- Documents.get(opts[:target].project_id, input.id),
         :ok <- published(d) do
      url = Publishing.url(d)
      docs = Publishing.at(d.project_id, d.slug)
      q = if match?([_], docs), do: "", else: "?lang=#{d.locale}"
      title = Plug.HTML.html_escape(d.title)

      {:ok,
       %{
         url: url <> q,
         version_url: "#{url}/v/#{d.published_version}#{q}",
         markdown_url: url <> ".md" <> q,
         json_url: url <> ".json" <> q,
         pdf_url: url <> ".pdf" <> q,
         subscribe_url: if(d.type == "subprocessors", do: url <> "/subscribe" <> q),
         languages: for(x <- docs, do: %{locale: x.locale, url: "#{url}?lang=#{x.locale}"}),
         snippets: %{
           link: ~s(<a href="#{url}#{q}">#{title}</a>),
           iframe:
             ~s(<iframe src="#{url}#{q}" title="#{title}" style="width:100%;height:80vh;border:0"></iframe>),
           fetch: ~s|const { html } = await (await fetch("#{url}.json#{q}")).json();|
         }
       }}
    end
  end

  defp published(%{published_version: nil} = d),
    do:
      {:error, Error.new(:conflict, "#{d.number} is not published: use legal_documents.publish")}

  defp published(_), do: :ok
end
