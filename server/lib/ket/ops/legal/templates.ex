defmodule Ket.Ops.Legal.TemplateItem do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Legal.Common

  OpenApiSpex.schema(%{
    title: "LegalTemplate",
    type: :object,
    properties: Common.template_properties()
  })
end

defmodule Ket.Ops.Legal.TemplateDetail do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Legal.Common
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "LegalTemplateDetail",
    type: :object,
    properties:
      Map.merge(Common.template_properties(), %{
        content: Common.content(),
        shown_version: Common.number("the version `content` is; 0: the unpublished draft"),
        envs: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "repo templates: slugs of the environments that have the file deployed"
        }
      })
  })

  @doc false
  def example(over \\ %{}),
    do:
      Common.template_example()
      |> Map.merge(%{content: Common.content_example(), shown_version: 1, envs: []})
      |> Map.merge(over)
end

defmodule Ket.Ops.Legal.TemplatesList do
  @moduledoc "Op `legal_templates.list` (22 §18)."

  alias Ket.Legal.Templates
  alias Ket.Ops.Legal.Common
  alias Ket.Ops.Page

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Legal.Template
    alias Ket.Ops.Legal.Common
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "LegalTemplatesListInput",
      type: :object,
      properties:
        Map.merge(Page.search_input("name or key"), %{
          project_id: Common.project(),
          type: Common.type(),
          audience: Common.audience(),
          source: Common.string("where it is kept", %{enum: Template.sources()})
        }),
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.TemplateItem
    alias Ket.Ops.Page
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "LegalTemplatesPage",
      type: :object,
      properties: %{templates: %Schema{type: :array, items: TemplateItem}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "legal_templates.list",
    summary: "List legal templates",
    description: """
    Lists the project's legal document templates by name: the built-in ones (source builtin, keys ket-dpa, ket-baa,
    ket-subprocessors, ket-ropa, ket-privacy-policy, ket-cookie-policy, ket-terms; starting points, not legal
    advice), stored ones written in Ket and repo ones (legal/<key>.md of a deployed commit). Without the text: use
    legal_templates.get. Paged with limit/after.
    """,
    permission: "legal:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/legal/templates"},
    risk: :read,
    toolset: :legal,
    examples: [
      %{
        input: %{project_id: Common.ids().project, type: "custom"},
        output: %{templates: [Common.template_example()], next: nil},
        note: "custom templates"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    filters = Map.take(input, [:type, :audience, :source])

    with {:ok, {rows, next}} <-
           Templates.list(opts[:target].project_id, filters, Page.opts(input)),
         do: {:ok, %{templates: Enum.map(rows, &Common.template/1), next: next}}
  end
end

defmodule Ket.Ops.Legal.TemplatesGet do
  @moduledoc "Op `legal_templates.get` (22 §18)."

  alias Ket.Legal.Templates
  alias Ket.Ops.Legal.{Common, TemplateDetail}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "LegalTemplatesGetInput",
      type: :object,
      properties: %{
        project_id: Common.project(),
        id: Common.template_id(),
        version:
          Common.number(
            "a version; 0: the draft. Default: the draft if there is one, else the last version"
          )
      },
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "legal_templates.get",
    summary: "Get a legal template",
    description: """
    Returns a legal template with its text: content.locales (title and Markdown body per locale), vars_schema (its own
    variables as JSON Schema) and filled_by (who fills each: owner, party or public). Shows the unpublished draft when
    there is one (shown_version 0), else the last version; version picks another.
    """,
    permission: "legal:read",
    scope: :project,
    input: Input,
    output: TemplateDetail,
    http: {:get, "/api/v1/projects/:project_id/legal/templates/:id"},
    risk: :read,
    toolset: :legal,
    examples: [
      %{
        input: %{project_id: Common.ids().project, id: "acme-nda"},
        output: TemplateDetail.example(),
        note: "by key"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, t} <- Templates.get(opts[:target].project_id, input.id),
         {:ok, content, n} <- Common.content_of(t, input.version),
         do: {:ok, Common.detail(t, content, n)}
  end
end

defmodule Ket.Ops.Legal.TemplatesVersions do
  @moduledoc "Op `legal_templates.versions` (22 §18)."

  alias Ket.Legal.Templates
  alias Ket.Ops.Legal.Common
  alias Ket.Ops.Page

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "LegalTemplatesVersionsInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{project_id: Common.project(), id: Common.template_id()}),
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
      title: "LegalTemplateVersionsPage",
      type: :object,
      properties: %{
        versions: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              version: Common.number(""),
              digest: Common.string("SHA-256 of the content"),
              commit: Common.nullable("the commit of a repo template"),
              note: Common.nullable("what changed"),
              created_by: Common.nullable(""),
              created_at: Common.at("")
            }
          }
        },
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "legal_templates.versions",
    summary: "List a legal template's versions",
    description:
      "Lists the immutable versions of a legal template, newest first, with the note, author and (repo templates) " <>
        "commit of each. Documents keep the version they were issued from. Paged with limit/after.",
    permission: "legal:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/legal/templates/:id/versions"},
    risk: :read,
    toolset: :legal,
    examples: [
      %{
        input: %{project_id: Common.ids().project, id: "acme-nda"},
        output: %{
          versions: [
            %{
              version: 1,
              digest: String.duplicate("ab", 32),
              commit: nil,
              note: "First version",
              created_by: Common.ids().member,
              created_at: Common.now()
            }
          ],
          next: nil
        },
        note: "every version"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, t} <- Templates.get(opts[:target].project_id, input.id),
         {:ok, {rows, next}} <- Templates.versions(t, limit: input.limit, after: input.after) do
      versions =
        for v <- rows do
          v
          |> Map.take(~w(version digest commit note created_by)a)
          |> Map.put(:created_at, v.inserted_at)
        end

      {:ok, %{versions: versions, next: next}}
    end
  end
end

defmodule Ket.Ops.Legal.TemplatesDiff do
  @moduledoc "Op `legal_templates.diff` (22 §18)."

  alias Ket.Legal.Templates
  alias Ket.Ops.Legal.Common

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "LegalTemplatesDiffInput",
      type: :object,
      properties: %{
        project_id: Common.project(),
        id: Common.template_id(),
        from: Common.number("version to compare from (default: the one before `to`)"),
        to:
          Common.number(
            "version to compare to; 0: the draft (default: the draft, else the last version)"
          ),
        locale: Common.locale()
      },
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
      title: "LegalTemplateDiff",
      type: :object,
      properties:
        Map.merge(Common.diff_properties(), %{
          from: Common.number(""),
          to: Common.number("0: the draft"),
          locale: Common.locale(),
          vars_changed: %Schema{
            type: :boolean,
            description: "vars_schema or filled_by differ too"
          }
        })
    })
  end

  use Ket.Op,
    name: "legal_templates.diff",
    summary: "Compare two versions of a legal template",
    description:
      "Line diff of a legal template's body between two versions (0 is the unpublished draft), as unified hunks with " <>
        "three lines of context. Default: what publishing the draft would change, else the last version against the one before.",
    permission: "legal:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/legal/templates/:id/diff"},
    risk: :read,
    toolset: :legal,
    examples: [
      %{
        input: %{project_id: Common.ids().project, id: "acme-nda", from: 1, to: 2},
        output:
          Map.merge(Common.diff_example(), %{from: 1, to: 2, locale: "en", vars_changed: false}),
        note: "what version 2 changed"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, t} <- Templates.get(opts[:target].project_id, input.id),
         {:ok, new, to} <- Common.content_of(t, input.to),
         from = input.from || if(to == 0, do: t.version, else: to - 1),
         {:ok, old} <- old(t, from) do
      locale = input.locale || new["default_locale"]
      body = &get_in(&1, ["locales", locale, "body"])

      {:ok,
       Map.merge(Common.diff(body.(old), body.(new)), %{
         from: from,
         to: to,
         locale: locale,
         vars_changed:
           Map.take(old, ~w(vars_schema filled_by)) != Map.take(new, ~w(vars_schema filled_by))
       })}
    end
  end

  # nothing came before version 1
  defp old(_t, n) when n < 1, do: {:ok, %{}}
  defp old(t, n), do: with({:ok, v} <- Templates.version(t, n), do: {:ok, v.content})
end

defmodule Ket.Ops.Legal.TemplatesCreate do
  @moduledoc "Op `legal_templates.create` (22 §18)."

  alias Ket.Legal.Templates
  alias Ket.Ops.Legal.{Common, TemplateDetail}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "LegalTemplatesCreateInput",
      type: :object,
      properties: %{
        project_id: Common.project(),
        key:
          Common.string("lower-case name, e.g. acme-nda; `ket-` is reserved", %{maxLength: 64}),
        name: Common.string("display name (default: the key)", %{maxLength: 200}),
        type: Common.type(),
        audience: Common.audience(),
        note:
          Common.string(
            "what changes in the draft; the default note of the version it becomes",
            %{
              maxLength: 500
            }
          ),
        content: Common.content()
      },
      required: [:project_id, :key, :content],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "legal_templates.create",
    summary: "Create a legal template",
    description: """
    Creates a legal template as an unpublished draft (publish it with legal_templates.publish). The body is Markdown
    with Liquid over owner.* (company facts), party.*, doc.* (number, date, effective_at…), generated.*
    (subprocessors, toms, retention…) and vars.* (declared in vars_schema). Signature tags {% signature "party" %},
    {% initials "party" %}, {% date_signed "party" %} (roles owner, party, witness) place boxes in the PDF; only
    templates for customers have them. Syntax, unknown names, undeclared variables and signature roles are checked: each
    problem is in details.errors. To start from a built-in template use legal_templates.duplicate.
    """,
    permission: "legal:write",
    scope: :project,
    input: Input,
    output: TemplateDetail,
    http: {:post, "/api/v1/projects/:project_id/legal/templates"},
    risk: :write,
    toolset: :legal,
    undo: {:inverse, "legal_templates.delete"},
    examples: [
      %{
        input: %{
          project_id: Common.ids().project,
          key: "acme-nda",
          name: "Mutual NDA",
          content: Common.content_example()
        },
        output: TemplateDetail.example(%{version: 0, has_draft: true, shown_version: 0}),
        note: "an NDA with one variable"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    attrs = %{
      key: input.key,
      name: input.name,
      type: input.type,
      audience: input.audience,
      note: input.note,
      content: Common.json(input.content)
    }

    with {:ok, t} <- Templates.create(opts[:target].project_id, attrs, actor.id) do
      {:ok, Common.detail(t, t.draft, 0), %{key: [nil, t.key], type: [nil, t.type]}}
    end
  end
end

defmodule Ket.Ops.Legal.TemplatesUpdate do
  @moduledoc "Op `legal_templates.update` (22 §18)."

  alias Ket.{Authz, Error}
  alias Ket.Legal.Templates
  alias Ket.Ops.Legal.{Common, TemplateDetail}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "LegalTemplatesUpdateInput",
      type: :object,
      properties: %{
        project_id: Common.project(),
        id: Common.template_id(),
        name: Common.string("display name", %{maxLength: 200}),
        type: Common.type(),
        audience: Common.audience(),
        note:
          Common.string(
            "what changes in the draft; the default note of the version it becomes",
            %{
              maxLength: 500
            }
          ),
        content: Common.content(),
        script_send: %Schema{
          type: :boolean,
          description:
            "let scripts send its documents for signature without a member (utils.legal.send); any template; a member with legal:admin only"
        }
      },
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "legal_templates.update",
    summary: "Change a legal template's draft",
    description: """
    Changes a stored legal template: name, type, audience, or its text in the draft (the published version stays in use
    until legal_templates.publish). Each key sent in content replaces that key (locales as a whole), omitted ones are kept.
    The draft is checked like on create. Built-in templates are read-only (legal_templates.duplicate), repo ones change in
    legal/<key>.md. script_send, a member's approval that scripts send its documents by themselves, works on every template.
    """,
    permission: "legal:write",
    scope: :project,
    input: Input,
    output: TemplateDetail,
    http: {:patch, "/api/v1/projects/:project_id/legal/templates/:id"},
    risk: :write,
    toolset: :legal,
    idempotent: true,
    examples: [
      %{
        input: %{
          project_id: Common.ids().project,
          id: "acme-nda",
          content: Map.take(Common.content_example(), [:locales])
        },
        output: TemplateDetail.example(%{has_draft: true, shown_version: 0}),
        note: "new text, not yet published"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with :ok <- approval(actor, input, opts[:target]),
         {:ok, t} <- Templates.get(opts[:target].project_id, input.id),
         attrs = %{
           name: input.name,
           type: input.type,
           audience: input.audience,
           note: input.note,
           content: input.content && Common.json(input.content)
         },
         {:ok, new} <- if(only_approval?(input), do: {:ok, t}, else: Templates.update(t, attrs)),
         {:ok, new} <- Templates.script_send(new, input.script_send),
         {:ok, content, n} <- Common.content_of(new, nil) do
      changes =
        for k <- [:name, :type, :audience, :script_send],
            Map.get(t, k) != Map.get(new, k),
            into: %{} do
          {k, [Map.get(t, k), Map.get(new, k)]}
        end

      changes =
        if t.draft == new.draft, do: changes, else: Map.put(changes, :draft, [nil, "changed"])

      {:ok, Common.detail(new, content, n), changes}
    end
  end

  defp only_approval?(input),
    do:
      input.script_send != nil and
        Enum.all?([input.name, input.type, input.audience, input.note, input.content], &is_nil/1)

  # sending is a member's decision, for one envelope or once for the template (22 §18)
  defp approval(_actor, %{script_send: nil}, _target), do: :ok

  defp approval(actor, _input, target) do
    if actor.kind == :member and actor.via != :mcp and Authz.can?(actor, "legal:admin", target),
      do: :ok,
      else:
        {:error,
         Error.new(
           :forbidden,
           "script_send is set by a member with legal:admin, not by keys, scripts or agents"
         )}
  end
end

defmodule Ket.Ops.Legal.TemplatesPublish do
  @moduledoc "Op `legal_templates.publish` (22 §18)."

  alias Ket.Legal.Templates
  alias Ket.Ops.Legal.{Common, TemplateDetail}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "LegalTemplatesPublishInput",
      type: :object,
      properties: %{
        project_id: Common.project(),
        id: Common.template_id(),
        note: Common.string("what changed (default: the draft's note)", %{maxLength: 500})
      },
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "legal_templates.publish",
    summary: "Publish a legal template's draft",
    description:
      "Makes the draft of a stored legal template its next version: new documents use it. Existing documents keep the " <>
        "version they were issued from until legal_documents.update with update_template. Nothing becomes public.",
    permission: "legal:write",
    scope: :project,
    input: Input,
    output: TemplateDetail,
    http: {:post, "/api/v1/projects/:project_id/legal/templates/:id/publish"},
    risk: :write,
    toolset: :legal,
    examples: [
      %{
        input: %{project_id: Common.ids().project, id: "acme-nda", note: "First version"},
        output: TemplateDetail.example(),
        note: "the draft is now version 1"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, t} <- Templates.get(opts[:target].project_id, input.id),
         {:ok, {new, v}} <- Templates.publish(t, input.note, actor.id),
         do: {:ok, Common.detail(new, v.content, v.version), %{version: [t.version, v.version]}}
  end
end

defmodule Ket.Ops.Legal.TemplatesDuplicate do
  @moduledoc "Op `legal_templates.duplicate` (22 §18)."

  alias Ket.Legal.Templates
  alias Ket.Ops.Legal.{Common, TemplateDetail}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "LegalTemplatesDuplicateInput",
      type: :object,
      properties: %{
        project_id: Common.project(),
        id: Common.template_id(),
        key: Common.string("key of the copy; `ket-` is reserved", %{maxLength: 64}),
        name: Common.string("name of the copy (default: \"… (copy)\")", %{maxLength: 200})
      },
      required: [:project_id, :id, :key],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "legal_templates.duplicate",
    summary: "Copy a legal template to edit it",
    description:
      "Copies any legal template (built-in, repo or stored) into a new stored one as an unpublished draft. This is how " <>
        "a built-in template is adapted: duplicate, change it with legal_templates.update, publish.",
    permission: "legal:write",
    scope: :project,
    input: Input,
    output: TemplateDetail,
    http: {:post, "/api/v1/projects/:project_id/legal/templates/:id/duplicate"},
    risk: :write,
    toolset: :legal,
    undo: {:inverse, "legal_templates.delete"},
    examples: [
      %{
        input: %{project_id: Common.ids().project, id: "ket-dpa", key: "acme-dpa"},
        output:
          TemplateDetail.example(%{
            key: "acme-dpa",
            name: "Data processing agreement (copy)",
            type: "dpa",
            version: 0,
            has_draft: true,
            shown_version: 0
          }),
        note: "adapt the built-in DPA"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, t} <- Templates.get(opts[:target].project_id, input.id),
         {:ok, new} <- Templates.duplicate(t, input.key, input.name, actor.id),
         do: {:ok, Common.detail(new, new.draft, 0), %{key: [nil, new.key], from: [nil, t.key]}}
  end
end

defmodule Ket.Ops.Legal.TemplatesDelete do
  @moduledoc "Op `legal_templates.delete` (22 §18)."

  alias Ket.Legal.Templates
  alias Ket.Ops.Legal.{Common, TemplateItem}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "LegalTemplatesDeleteInput",
      type: :object,
      properties: %{project_id: Common.project(), id: Common.template_id()},
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "legal_templates.delete",
    summary: "Delete a legal template",
    description:
      "Deletes a stored legal template, or a repo one whose file is no longer deployed to any environment. Documents " <>
        "issued from it keep their version and can still be rendered. Built-in templates cannot be deleted.",
    permission: "legal:delete",
    scope: :project,
    input: Input,
    output: TemplateItem,
    http: {:delete, "/api/v1/projects/:project_id/legal/templates/:id"},
    risk: :destructive,
    confirm: :destructive,
    toolset: :legal,
    examples: [
      %{
        input: %{project_id: Common.ids().project, id: "acme-nda"},
        output: Common.template_example(),
        note: "the deleted template"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, t} <- Templates.get(opts[:target].project_id, input.id),
         {:ok, gone} <- Templates.delete(t),
         do: {:ok, Common.template(gone), %{key: [t.key, nil]}}
  end
end

defmodule Ket.Ops.Legal.TemplatesPreview do
  @moduledoc "Op `legal_templates.preview` (22 §18)."

  alias Ket.Legal.{Documents, Facts, Markdown, Parties, Render, Templates}
  alias Ket.Ops.Legal.Common

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "LegalTemplatesPreviewInput",
      type: :object,
      properties: %{
        project_id: Common.project(),
        id: Common.template_id(),
        version:
          Common.number("a version; 0: the draft (default: the draft, else the last version)"),
        content: Common.content(),
        locale: Common.locale(),
        party_id: Common.party_id(),
        vars: Common.vars(),
        env_id:
          Common.env("the environment to read the facts from; default: the first production one"),
        pdf: %Schema{type: :boolean, description: "also lay out the PDF (default false)"}
      },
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
      title: "LegalTemplatePreview",
      type: :object,
      properties: %{
        title: Common.string(""),
        locale: Common.locale(),
        markdown: Common.string("the filled text"),
        html: Common.string("the same as safe HTML"),
        missing: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description:
            "empty variables the text prints, shown as [name]; a document cannot be rendered with any"
        },
        pdf: Common.nullable("base64 PDF (with pdf: true)"),
        pages: %Schema{type: :integer, nullable: true},
        fields: Common.fields_schema()
      }
    })
  end

  use Ket.Op,
    name: "legal_templates.preview",
    summary: "Preview a legal template",
    description: """
    Fills a legal template without saving anything: with the project's company facts, the facts of an environment
    (subprocessors, measures, retention…), vars, and a party when party_id is given. Empty variables show as
    [party.vat_number] and are listed in missing. content previews unsaved changes over the draft. pdf: true also returns
    the laid-out PDF (base64) and the boxes of its signature tags.
    """,
    permission: "legal:write",
    scope: :project,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/projects/:project_id/legal/templates/:id/preview"},
    risk: :read,
    toolset: :legal,
    pii_output: true,
    examples: [
      %{
        input: %{project_id: Common.ids().project, id: "acme-nda", vars: %{"months" => 12}},
        output: %{
          title: "Mutual NDA",
          locale: "en",
          markdown: "# Mutual NDA\n\nBetween Acme Ltd and [party.legal_name], for 12 months.",
          html:
            "<h1>Mutual NDA</h1>\n<p>Between Acme Ltd and [party.legal_name], for 12 months.</p>\n",
          missing: ["party.legal_name"],
          pdf: nil,
          pages: nil,
          fields: []
        },
        note: "no party yet"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]
    pid = target.project_id
    vars = input.vars || %{}

    with {:ok, t} <- Templates.get(pid, input.id),
         {:ok, saved, _} <- Common.content_of(t, input.version),
         content = Map.merge(saved, Common.json(input.content || %{})),
         :ok <- Render.check(content, t.type, t.audience),
         :ok <- Render.check_vars(content, vars, partial: true),
         {:ok, locale} <- locale(content, input.locale),
         {:ok, party} <- party(pid, input.party_id, opts[:mask_pii]),
         {:ok, env} <- Common.env_for(actor, pid, input.env_id),
         settings = Documents.settings(pid),
         title = content["locales"][locale]["title"],
         draft = %{
           number: "DRAFT",
           title: title,
           type: t.type,
           locale: locale,
           effective_at: nil,
           expires_at: nil
         },
         ctx = %{
           company: settings.company,
           party: party,
           facts: Facts.snapshot(target.org_id, env),
           vars: vars,
           doc: Documents.doc(draft, 1)
         },
         {:ok, md, missing} <-
           Render.fill(content["locales"][locale]["body"], Render.data(content, ctx), locale),
         {:ok, out} <-
           pdf(input.pdf, md, %{
             title: title,
             lang: locale,
             paper: settings.paper,
             footer: "DRAFT"
           }) do
      {:ok,
       %{
         title: title,
         locale: locale,
         markdown: md,
         html: md |> Markdown.blocks() |> Markdown.html(),
         missing: missing,
         pdf: out[:pdf] && Base.encode64(out.pdf),
         pages: out[:pages],
         fields: out[:fields] || []
       }}
    end
  end

  defp locale(content, nil), do: {:ok, content["default_locale"]}

  defp locale(content, locale) do
    if Map.has_key?(content["locales"], locale),
      do: {:ok, locale},
      else: {:error, Ket.Error.new(:invalid_input, "the template has no locale #{locale}")}
  end

  defp party(_pid, nil, _mask), do: {:ok, nil}

  # without pii:read the people of the party stay empty
  defp party(pid, id, mask) do
    with {:ok, p} <- Parties.get(pid, id), do: {:ok, if(mask, do: %{p | people: %{}}, else: p)}
  end

  defp pdf(true, md, meta), do: Render.pdf(md, meta)
  defp pdf(_, _md, _meta), do: {:ok, %{}}
end
