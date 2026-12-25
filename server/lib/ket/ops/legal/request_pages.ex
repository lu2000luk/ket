defmodule Ket.Ops.Legal.RequestPageSchemas do
  @moduledoc false
  # shared schemas and views of `legal_request_pages.*` (22 §16, §18)
  alias Ket.Legal.{RequestCopy, RequestForm, RequestPage, RequestPages}
  alias Ket.Ops.Legal.Common
  alias OpenApiSpex.Schema

  @id "lrp_01h455vb4pex5vsknk084sn02q"

  def id, do: @id
  def ref, do: Common.string("`lrp_` id or slug", %{maxLength: 64})

  def ref_input(title, more \\ %{}) do
    %{
      title: title,
      type: :object,
      properties: Map.merge(%{project_id: Common.project(), id: ref()}, more),
      required: [:project_id, :id],
      additionalProperties: false
    }
  end

  defp object(props, description, required \\ []),
    do: %Schema{
      type: :object,
      properties: props,
      required: required,
      additionalProperties: false,
      description: description
    }

  defp list(items, max, description),
    do: %Schema{type: :array, items: items, maxItems: max, description: description}

  defp int(min, max, description),
    do: Common.number(description, %{minimum: min, maximum: max})

  defp bool(description), do: %Schema{type: :boolean, description: description}

  defp texts(max, description),
    do: %Schema{
      type: :object,
      additionalProperties: %Schema{type: :string, maxLength: max},
      description: description <> ", `{locale: text}`"
    }

  def head do
    %{
      name: Common.string("what members call it", %{minLength: 1, maxLength: 120}),
      slug:
        Common.string(
          "the last part of its address: lowercase letters, digits and dashes, unique in the project",
          %{minLength: 1, maxLength: 64}
        ),
      env_id:
        Common.env(
          "the environment whose facts, email connection and integrations it uses; default: the first production one"
        )
    }
  end

  @doc false
  def parts do
    rules = %{enum: ~w(required optional off)}

    %{
      documents:
        list(
          object(
            %{
              template: Common.string("a customer template: `lgt_` id or key", %{maxLength: 128}),
              label: texts(200, "default: the template's title"),
              help: texts(1000, "shown under it in the choice"),
              approval:
                Common.string("auto: issued at once; review (default): a member approves", %{
                  enum: ~w(auto review)
                }),
              vars: %{
                list(
                  %Schema{type: :string, maxLength: 64},
                  50,
                  "variables of the template to ask for, in order; default: all marked public in its filled_by. Ones " <>
                    "marked party may be listed too"
                )
                | nullable: true
              }
            },
            nil,
            [:template]
          ),
          20,
          "the documents offered, in order; default ket-dpa with review"
        ),
      fields:
        object(
          %{
            address: Common.string("default required", rules),
            country: Common.string("default required", rules),
            registration_number: Common.string("default optional", rules),
            vat_number: Common.string("default off", rules),
            website: Common.string("default optional", rules),
            signatory_title: Common.string("default required", rules)
          },
          "what the form asks besides the company's name and the signer's name and email"
        ),
      custom_fields:
        list(
          object(
            %{
              key: Common.string("", %{pattern: "^[a-z][a-z0-9_]{0,39}$"}),
              kind: Common.string("", %{enum: ~w(text textarea select checkbox)}),
              label: texts(200, "the question"),
              help: texts(1000, "shown under it"),
              required: bool("default false"),
              options:
                list(%Schema{type: :string, minLength: 1, maxLength: 200}, 100, "of a select")
            },
            nil,
            [:key, :kind]
          ),
          30,
          "more questions; the answers are for you (legal_requests.get custom), not in the document"
        ),
      verification: verification(),
      protection: protection(),
      signing:
        object(
          %{
            provider:
              Common.string("ket (default): the built-in e-signature; default: the project's", %{
                enum: ~w(ket default)
              }),
            countersign:
              Common.string(
                "manual (default): you sign after the customer; auto: with the member's stored signature, needs " <>
                  "auto_countersign (legal_settings.set_signature)",
                %{enum: ~w(manual auto)}
              ),
            member_id:
              Common.nullable("the signing authority; default: the first of the project", %{
                maxLength: 64
              }),
            expiry_days: %{int(1, 180, "default: the project's") | nullable: true}
          },
          "how the document is signed"
        ),
      content: %Schema{
        type: :object,
        description:
          "locale → text key → text, in place of the English default; legal is Markdown above the button, empty by " <>
            "default. Keys: " <> Enum.join(RequestCopy.keys(), ", "),
        additionalProperties: %Schema{
          type: :object,
          additionalProperties: %Schema{type: :string, maxLength: 5000}
        }
      },
      locales: list(Common.locale(), 50, "the first is the default; default [\"en\"]"),
      theme: Common.theme(),
      notify:
        list(
          %Schema{type: :string, minLength: 1, maxLength: 120},
          20,
          "notification integrations told when a request waits for a member"
        )
    }
  end

  defp verification do
    object(
      %{
        email: Common.string("link (default) or code", %{enum: ~w(link code)}),
        link_ttl_min: int(10, 10_080, "minutes a link works, default 1440"),
        code_ttl_min: int(5, 1440, "minutes a code works, default 15"),
        code_attempts: int(1, 20, "tries per code, default 5"),
        expires_days:
          int(1, 90, "days to confirm the address, and then to send the request; default 7"),
        require_domain_match:
          bool(
            "the email must be at the domain of the website, at one of allowed_domains or at a group's domain; " <>
              "default false"
          ),
        allowed_domains:
          list(
            %Schema{type: :string, maxLength: 253},
            1000,
            "company domains that always match; the page does not reveal them, a customer who fits none waits for a member"
          ),
        group_type:
          Common.nullable(
            "a group type whose groups match by group_property; the new party is linked to the group",
            %{maxLength: 64}
          ),
        group_property:
          Common.string("the group property that holds the bare domain, default domain", %{
            minLength: 1,
            maxLength: 200
          })
      },
      "how a customer proves who they are"
    )
  end

  defp protection do
    object(
      %{
        captcha:
          object(
            %{
              integration: Common.nullable("name of a cap integration", %{maxLength: 120}),
              mode:
                Common.string("default suspicious once an integration is named", %{
                  enum: ~w(off suspicious always)
                })
            },
            nil
          ),
        rate:
          object(
            %{
              ip_per_hour: int(1, 10_000, "default 5"),
              ip_per_day: int(1, 100_000, "default 20"),
              page_per_hour: int(1, 1_000_000, "default 200"),
              address_open: int(1, 1000, "confirmed open requests per email address, default 3"),
              emails_per_request: int(1, 100, "default 3"),
              emails_per_address_day: int(1, 1000, "default 5")
            },
            "limits"
          ),
        allowed_origins:
          list(
            %Schema{type: :string, pattern: "^https?://[^/\\s;,]+$", maxLength: 300},
            50,
            "sites that may show the page in a frame, e.g. https://example.com; empty: none"
          ),
        min_fill_s: int(0, 60, "faster ones are spam, default 3"),
        form_ttl_s: int(300, 604_800, "seconds a loaded form can be sent, default 86400"),
        retention_days:
          int(1, 3650, "days until rejected, expired and spam requests are erased, default 90")
      },
      "abuse limits"
    )
  end

  def problem,
    do: %Schema{
      type: :object,
      properties: %{code: %Schema{type: :string}, message: %Schema{type: :string}}
    }

  def summary do
    %{
      id: Common.string("`lrp_` id"),
      project_id: Common.string(""),
      env_id: Common.string(""),
      name: Common.string(""),
      slug: Common.string(""),
      status:
        Common.string("closed: no new requests, the ones there are go on", %{
          enum: RequestPage.statuses()
        }),
      version: Common.number("0: never published"),
      published_at: Common.at_or_null(""),
      changed: %Schema{type: :boolean, description: "the draft differs from what is published"},
      url: Common.string("the public address"),
      created_by: Common.nullable(""),
      created_at: Common.at(""),
      updated_at: Common.at("")
    }
  end

  def view(p) do
    p
    |> Map.take(
      ~w(id project_id env_id name slug status version published_at created_by updated_at)a
    )
    |> Map.merge(%{
      created_at: p.inserted_at,
      changed: p.published != nil and p.published != p.draft,
      url: RequestPages.url(p)
    })
  end

  def full(p),
    do: Map.merge(view(p), Map.new(RequestForm.parts(), &{&1, p.draft[to_string(&1)]}))

  def example(over \\ %{}) do
    Map.merge(
      %{
        id: @id,
        project_id: Common.ids().project,
        env_id: Common.ids().env,
        name: "DPA requests",
        slug: "dpa",
        status: "published",
        version: 1,
        published_at: Common.now(),
        changed: false,
        url: "https://ket.example.com/p/v1/legal/acme/app/request/dpa",
        created_by: Common.ids().member,
        created_at: Common.now(),
        updated_at: Common.now()
      },
      over
    )
  end

  def full_example(over \\ %{}) do
    parts = Map.new(RequestForm.new(%{}), fn {k, v} -> {String.to_existing_atom(k), v} end)
    parts |> Map.merge(example()) |> Map.merge(over)
  end

  # the parts given, without the casts' nils
  def given(input, keys),
    do: input |> Map.take(keys) |> Map.reject(fn {_, v} -> is_nil(v) end) |> Common.json()

  def changes(old, new) do
    keys = for {k, v} <- new.draft, v != old.draft[k], do: k

    head =
      for k <- ~w(name slug env_id status version)a,
          Map.get(old, k) != Map.get(new, k),
          into: %{},
          do: {k, [Map.get(old, k), Map.get(new, k)]}

    head
    |> Map.merge(if keys == [], do: %{}, else: %{parts: [nil, Enum.sort(keys)]})
    |> Map.put(:page_id, [new.id, new.id])
  end
end

defmodule Ket.Ops.Legal.RequestPageItem do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Legal.RequestPageSchemas, as: S

  OpenApiSpex.schema(%{
    title: "LegalRequestPage",
    type: :object,
    properties: Map.merge(S.summary(), S.parts())
  })
end

defmodule Ket.Ops.Legal.RequestPagesList do
  @moduledoc "Op `legal_request_pages.list` (22 §18)."
  alias Ket.Legal.RequestPages
  alias Ket.Ops.Legal.Common
  alias Ket.Ops.Legal.RequestPageSchemas, as: S
  alias Ket.Ops.Page

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "LegalRequestPagesListInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          project_id: Common.project(),
          q: Common.string("searches name and slug", %{maxLength: 200})
        }),
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Page
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "LegalRequestPagesPage",
      type: :object,
      properties: %{
        pages: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties:
              Map.put(S.summary(), :requests, %Schema{
                type: :object,
                additionalProperties: %Schema{type: :integer},
                description: "its requests by status"
              })
          }
        },
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "legal_request_pages.list",
    summary: "List legal request pages",
    description:
      "Lists the public pages where customers ask for a DPA, BAA or custom agreement, by name, with the number of " <>
        "requests per status (legal_requests.list page_id shows them). q searches name and slug. Paged with limit/after.",
    permission: "legal:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/legal/request_pages"},
    risk: :read,
    toolset: :legal,
    examples: [
      %{
        input: %{project_id: Common.ids().project},
        output: %{
          pages: [S.example(%{requests: %{"needs_review" => 2, "signed" => 14}})],
          next: nil
        },
        note: "two wait"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {rows, next}} <- RequestPages.list(opts[:target].project_id, Page.opts(input)),
         do:
           {:ok, %{pages: for({p, n} <- rows, do: Map.put(S.view(p), :requests, n)), next: next}}
  end
end

defmodule Ket.Ops.Legal.RequestPagesGet do
  @moduledoc "Op `legal_request_pages.get` (22 §18)."
  alias Ket.Legal.RequestPages
  alias Ket.Ops.Legal.{Common, RequestPageItem}
  alias Ket.Ops.Legal.RequestPageSchemas, as: S

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(S.ref_input("LegalRequestPagesGetInput"))
  end

  use Ket.Op,
    name: "legal_request_pages.get",
    summary: "Get a legal request page",
    description:
      "Returns the draft of a request page with every setting: documents, fields, verification, limits, signing, texts " <>
        "and look. changed says whether the public still gets an older version.",
    permission: "legal:read",
    scope: :project,
    input: Input,
    output: RequestPageItem,
    http: {:get, "/api/v1/projects/:project_id/legal/request_pages/:id"},
    risk: :read,
    toolset: :legal,
    examples: [
      %{
        input: %{project_id: Common.ids().project, id: "dpa"},
        output: S.full_example(),
        note: "by slug"
      }
    ]

  @impl true
  def run(_actor, input, opts),
    do:
      with({:ok, p} <- RequestPages.get(opts[:target].project_id, input.id), do: {:ok, S.full(p)})
end

defmodule Ket.Ops.Legal.RequestPagesCreate do
  @moduledoc "Op `legal_request_pages.create` (22 §18)."
  alias Ket.Legal.{RequestForm, RequestPages}
  alias Ket.Ops.Legal.{Common, RequestPageItem}
  alias Ket.Ops.Legal.RequestPageSchemas, as: S
  import Ket.Ops.DsrForms.Schemas, only: [store_logo: 1]

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "LegalRequestPagesCreateInput",
      type: :object,
      properties: S.head() |> Map.merge(S.parts()) |> Map.put(:project_id, Common.project()),
      required: [:project_id, :name, :slug],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "legal_request_pages.create",
    summary: "Create a legal request page",
    description: """
    Creates the draft of a public page where customers ask for an agreement, check it filled in with their company, and
    sign it. Without documents it offers ket-dpa. approval review (default) leaves each request to
    legal_requests.approve; auto issues it once the email address is proven. A variable of a template is asked for when
    its filled_by says public. Nothing is public before legal_request_pages.publish. The templates are starting points,
    not legal advice.
    """,
    permission: "legal:admin",
    scope: :project,
    input: Input,
    output: RequestPageItem,
    http: {:post, "/api/v1/projects/:project_id/legal/request_pages"},
    risk: :write,
    toolset: :legal,
    undo: {:inverse, "legal_request_pages.delete"},
    examples: [
      %{
        input: %{
          project_id: Common.ids().project,
          name: "DPA requests",
          slug: "dpa",
          verification: %{require_domain_match: true}
        },
        output: S.full_example(%{status: "draft", version: 0, published_at: nil}),
        note: "the customer's email must be at the domain of their website"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    keys = [:name, :slug, :env_id | RequestForm.parts()]

    with {:ok, input} <- store_logo(input),
         {:ok, p} <- RequestPages.create(opts[:target].project_id, S.given(input, keys), actor.id),
         do: {:ok, S.full(p), %{page_id: [nil, p.id], slug: [nil, p.slug]}}
  end
end

defmodule Ket.Ops.Legal.RequestPagesUpdate do
  @moduledoc "Op `legal_request_pages.update` (22 §18)."
  alias Ket.Legal.{RequestForm, RequestPages}
  alias Ket.Ops.Legal.{Common, RequestPageItem}
  alias Ket.Ops.Legal.RequestPageSchemas, as: S
  import Ket.Ops.DsrForms.Schemas, only: [store_logo: 1]

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      S.ref_input("LegalRequestPagesUpdateInput", Map.merge(S.head(), S.parts()))
    )
  end

  use Ket.Op,
    name: "legal_request_pages.update",
    summary: "Change a legal request page",
    description:
      "Changes the draft of a request page. A part given (documents, fields, verification, protection…) replaces that " <>
        "part whole: settings left out of it get their defaults. The public keeps the published version until " <>
        "legal_request_pages.publish, only a new slug counts at once and breaks links to the old one.",
    permission: "legal:admin",
    scope: :project,
    input: Input,
    output: RequestPageItem,
    http: {:patch, "/api/v1/projects/:project_id/legal/request_pages/:id"},
    risk: :write,
    toolset: :legal,
    examples: [
      %{
        input: %{
          project_id: Common.ids().project,
          id: "dpa",
          documents: [%{template: "ket-dpa", approval: "auto"}, %{template: "ket-baa"}]
        },
        output:
          S.full_example(%{
            changed: true,
            documents: [
              %{template: "ket-dpa", label: %{}, help: %{}, approval: "auto", vars: nil},
              %{template: "ket-baa", label: %{}, help: %{}, approval: "review", vars: nil}
            ]
          }),
        note: "offer two documents"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    keys = [:name, :slug, :env_id | RequestForm.parts()]

    with {:ok, old} <- RequestPages.get(opts[:target].project_id, input.id),
         {:ok, input} <- store_logo(input),
         {:ok, p} <- RequestPages.update(old, S.given(input, keys)),
         do: {:ok, S.full(p), S.changes(old, p)}
  end
end

defmodule Ket.Ops.Legal.RequestPagesPublish do
  @moduledoc "Op `legal_request_pages.publish` (22 §18)."
  alias Ket.Legal.RequestPages
  alias Ket.Ops.Legal.{Common, RequestPageItem}
  alias Ket.Ops.Legal.RequestPageSchemas, as: S

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(S.ref_input("LegalRequestPagesPublishInput"))
  end

  use Ket.Op,
    name: "legal_request_pages.publish",
    summary: "Publish a legal request page",
    description: """
    Serves the draft to the public as the next version; opens a closed page again. Refused (invalid_input,
    details.problems) when a document could never be issued: a template that is missing or has no box for the customer's
    signature, an owner fact or variable the text prints and nobody fills, no signing authority, countersign auto
    without a stored signature; and when no email can be sent, KET_PUBLIC_URL is not set, or an integration it names
    does not exist. With approval auto, strangers get agreements that bind you without a member looking.
    """,
    permission: "legal:admin",
    scope: :project,
    input: Input,
    output: RequestPageItem,
    http: {:post, "/api/v1/projects/:project_id/legal/request_pages/:id/publish"},
    risk: :egress,
    confirm: :always,
    toolset: :legal,
    undo: {:inverse, "legal_request_pages.close"},
    examples: [
      %{
        input: %{project_id: Common.ids().project, id: "dpa"},
        output: S.full_example(),
        note: "serve the draft"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, old} <- RequestPages.get(opts[:target].project_id, input.id),
         {:ok, p} <- RequestPages.publish(old),
         do: {:ok, S.full(p), S.changes(old, p)}
  end
end

defmodule Ket.Ops.Legal.RequestPagesClose do
  @moduledoc "Op `legal_request_pages.close` (22 §18)."
  alias Ket.Legal.RequestPages
  alias Ket.Ops.Legal.{Common, RequestPageItem}
  alias Ket.Ops.Legal.RequestPageSchemas, as: S

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(S.ref_input("LegalRequestPagesCloseInput"))
  end

  use Ket.Op,
    name: "legal_request_pages.close",
    summary: "Close a legal request page",
    description:
      "Takes no new requests: visitors get the closed text. Requests there are go on and their status pages stay. " <>
        "legal_request_pages.publish opens the page again.",
    permission: "legal:admin",
    scope: :project,
    input: Input,
    output: RequestPageItem,
    http: {:post, "/api/v1/projects/:project_id/legal/request_pages/:id/close"},
    risk: :write,
    toolset: :legal,
    undo: {:inverse, "legal_request_pages.publish"},
    examples: [
      %{
        input: %{project_id: Common.ids().project, id: "dpa"},
        output: S.full_example(%{status: "closed"}),
        note: "take no new requests"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, old} <- RequestPages.get(opts[:target].project_id, input.id),
         {:ok, p} <- RequestPages.close(old),
         do: {:ok, S.full(p), S.changes(old, p)}
  end
end

defmodule Ket.Ops.Legal.RequestPagesDelete do
  @moduledoc "Op `legal_request_pages.delete` (22 §18)."
  alias Ket.Legal.RequestPages
  alias Ket.Ops.Legal.Common
  alias Ket.Ops.Legal.RequestPageSchemas, as: S

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(S.ref_input("LegalRequestPagesDeleteInput"))
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "LegalRequestPagesDeleted",
      type: :object,
      properties: %{id: %Schema{type: :string}, deleted: %Schema{type: :boolean}}
    })
  end

  use Ket.Op,
    name: "legal_request_pages.delete",
    summary: "Delete a legal request page",
    description:
      "Deletes a request page: its address answers 404 and its slug is free again. Its requests, documents and " <>
        "signatures stay and go on.",
    permission: "legal:admin",
    scope: :project,
    input: Input,
    output: Output,
    http: {:delete, "/api/v1/projects/:project_id/legal/request_pages/:id"},
    risk: :destructive,
    toolset: :legal,
    undo: :irreversible,
    examples: [
      %{
        input: %{project_id: Common.ids().project, id: "dpa"},
        output: %{id: S.id(), deleted: true},
        note: "remove a page"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, p} <- RequestPages.get(opts[:target].project_id, input.id),
         {:ok, _} <- RequestPages.delete(p),
         do: {:ok, %{id: p.id, deleted: true}, %{page_id: [p.id, nil], slug: [p.slug, nil]}}
  end
end

defmodule Ket.Ops.Legal.RequestPagesPreview do
  @moduledoc "Op `legal_request_pages.preview` (22 §18)."
  alias Ket.Legal.{RequestForm, RequestPages}
  alias Ket.Ops.Legal.Common
  alias Ket.Ops.Legal.RequestPageSchemas, as: S

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Legal.RequestHtml
    alias Ket.Ops.Legal.Common
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(
      S.ref_input("LegalRequestPagesPreviewInput", %{
        locale: Common.string("default: the page's first locale", %{maxLength: 20}),
        page: Common.string("what to show, default form", %{enum: RequestHtml.previews()}),
        document:
          Common.string("one of the documents offered, default the first", %{maxLength: 128}),
        scheme: Common.string("default: the page's own", %{enum: ~w(light dark)}),
        draft: %Schema{
          type: :object,
          properties: Map.merge(S.head(), S.parts()),
          additionalProperties: false,
          description:
            "changes on top of the draft, as legal_request_pages.update takes them; not saved"
        }
      })
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "LegalRequestPagesPreviewOutput",
      type: :object,
      properties: %{
        html:
          Common.string(
            "the page as the public would see it, complete in itself (an iframe's srcdoc)"
          ),
        locale: Common.string(""),
        missing: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "text keys this locale leaves to the English default"
        },
        strings: %Schema{
          type: :object,
          additionalProperties: %Schema{type: :string},
          description: "what each text key says in this locale while content does not replace it"
        },
        problems: %Schema{
          type: :array,
          items: S.problem(),
          description: "what stops the draft from being published"
        }
      }
    })
  end

  use Ket.Op,
    name: "legal_request_pages.preview",
    summary: "Preview a legal request page",
    description:
      "Shows the draft of a request page without publishing it: the HTML of one of its pages with sample values (check " <>
        "has the filled document), the texts missing in the locale, and what stops it from being published. draft tries " <>
        "changes on top. Saves nothing and sends nothing.",
    permission: "legal:admin",
    scope: :project,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/projects/:project_id/legal/request_pages/:id/preview"},
    risk: :read,
    toolset: :legal,
    examples: [
      %{
        input: %{project_id: Common.ids().project, id: "dpa", page: "form"},
        output: %{
          html: "<!doctype html><html lang=\"en\" dir=\"ltr\">…</html>",
          locale: "en",
          missing: [],
          strings: %{"title" => "Request an agreement"},
          problems: []
        },
        note: "the form"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    draft = S.given(input.draft || %{}, [:name, :slug, :env_id | RequestForm.parts()])

    with {:ok, p} <- RequestPages.get(opts[:target].project_id, input.id),
         {:ok, p} <- RequestPages.overlay(p, draft),
         do: {:ok, RequestPages.preview(p, Map.take(input, [:locale, :page, :document, :scheme]))}
  end
end

defmodule Ket.Ops.Legal.RequestPagesEmbedCode do
  @moduledoc "Op `legal_request_pages.embed_code` (22 §18)."
  alias Ket.Legal.RequestPages
  alias Ket.Ops.Legal.Common
  alias Ket.Ops.Legal.RequestPageSchemas, as: S

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(S.ref_input("LegalRequestPagesEmbedCodeInput"))
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Legal.RequestPage
    alias Ket.Ops.Legal.Common
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "LegalRequestPagesEmbedCodeOutput",
      type: :object,
      properties: %{
        url: Common.string("the public address"),
        status: Common.string("", %{enum: RequestPage.statuses()}),
        allowed_origins: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description:
            "the sites that may frame the page; without the site here only the link works"
        },
        snippets: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              kind: Common.string("", %{enum: ~w(link iframe)}),
              title: Common.string(""),
              language: Common.string(""),
              content: Common.string("")
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "legal_request_pages.embed_code",
    summary: "Get the code that puts a legal request page on a site",
    description:
      "The address of a request page and copy-paste code for it: a link, and a frame, which needs the site's origin in " <>
        "protection.allowed_origins (legal_request_pages.update, then .publish).",
    permission: "legal:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/legal/request_pages/:id/embed_code"},
    risk: :read,
    toolset: :legal,
    examples: [
      %{
        input: %{project_id: Common.ids().project, id: "dpa"},
        output: %{
          url: "https://ket.example.com/p/v1/legal/acme/app/request/dpa",
          status: "published",
          allowed_origins: ["https://example.com"],
          snippets:
            RequestPages.snippets("https://ket.example.com/p/v1/legal/acme/app/request/dpa")
        },
        note: "for the footer of your site"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, p} <- RequestPages.get(opts[:target].project_id, input.id) do
      url = RequestPages.url(p)

      {:ok,
       %{
         url: url,
         status: p.status,
         allowed_origins: (p.published || p.draft)["protection"]["allowed_origins"],
         snippets: RequestPages.snippets(url)
       }}
    end
  end
end
