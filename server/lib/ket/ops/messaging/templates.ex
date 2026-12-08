defmodule Ket.Ops.Messaging.TemplateView do
  @moduledoc false
  # views and examples of the template Ops (05 §11.5, roadmap #211)
  require OpenApiSpex
  alias Ket.Messaging.{Template, Templates}
  alias OpenApiSpex.Schema

  @prj "prj_01h455vb4pex5vsknk084sn02q"
  @tpl "tpl_01h455vb4pex5vsknk084sn02q"
  @at "2026-03-01T10:00:00.000Z"

  def prj_example, do: @prj

  def obj(desc), do: %Schema{type: :object, additionalProperties: true, description: desc}

  def content,
    do:
      obj(
        "stored content: {default_locale, locales: {<locale>: {subject, preheader, mjml | html | tsx, text, " <>
          "json}}}; email needs subject and mjml, html or tsx (a React email with react-email components and " <>
          "the V/If/Each/v helpers of @ket/ui-kit/email; front matter render: static | per_message), " <>
          "slack/discord text, webhook and in_app json"
      )

  def repo_paths,
    do:
      obj(
        "repo source: {default_locale, locales: {<locale>: {body: \"templates/welcome/en.mjml\", text?: " <>
          "\"templates/welcome/en.txt\"}}}; body .mjml, .html, .tsx (React email), .json or .txt; it may " <>
          "start with subject/preheader (and for .tsx render) front matter"
      )

  def vars_schema,
    do:
      obj(
        "JSON Schema of vars, plus kv (allowlisted User Store keys) and event_counts (event names)"
      )

  def error_item,
    do: %Schema{
      type: :object,
      properties: %{
        locale: %Schema{type: :string, nullable: true},
        part: %Schema{type: :string, nullable: true},
        message: %Schema{type: :string},
        reason: %Schema{type: :string, nullable: true, description: "mjml_unavailable, can_spam"}
      }
    }

  @version_schema %Schema{
    type: :object,
    nullable: true,
    properties: %{
      version: %Schema{type: :integer},
      content: %Schema{type: :object, additionalProperties: true},
      compiled: %Schema{
        type: :object,
        additionalProperties: true,
        description:
          "per locale the parts as sent (MJML already HTML, Liquid kept), flags, warnings"
      },
      commit: %Schema{
        type: :string,
        nullable: true,
        description: "repo: the commit the files came from"
      },
      warnings: %Schema{type: :array, items: %Schema{type: :string}},
      created_by: %Schema{type: :string},
      created_at: %Schema{type: :string, format: :"date-time"}
    }
  }

  def version_schema, do: @version_schema

  OpenApiSpex.schema(%{
    title: "MessageTemplate",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`tpl_` id"},
      project_id: %Schema{type: :string},
      key: %Schema{type: :string},
      name: %Schema{type: :string},
      channel: %Schema{type: :string, enum: Template.channels()},
      category: %Schema{type: :string, enum: Template.categories()},
      topic: %Schema{type: :string, nullable: true, description: "subscription topic key"},
      source: %Schema{type: :string, enum: ~w(stored repo)},
      repo_paths: %Schema{type: :object, additionalProperties: true, nullable: true},
      vars_schema: %Schema{type: :object, additionalProperties: true},
      current_version: %Schema{type: :integer, description: "0 before the first save"},
      version: @version_schema,
      created_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  def render(t, v \\ nil),
    do: %{
      id: t.id,
      project_id: t.project_id,
      key: t.key,
      name: t.name,
      channel: t.channel,
      category: t.category,
      topic: Templates.topic_key(t),
      source: t.source,
      repo_paths: t.repo_paths,
      vars_schema: t.vars_schema || %{},
      current_version: t.current_version,
      version: v && version(v),
      created_at: t.inserted_at,
      updated_at: t.updated_at
    }

  def version(v),
    do: %{
      version: v.version,
      content: v.content,
      compiled: v.compiled,
      commit: v.content["commit"],
      warnings: v.compiled["warnings"] || [],
      created_by: v.created_by,
      created_at: v.inserted_at
    }

  def summary(v), do: Map.drop(version(v), [:content, :compiled])

  @content %{
    "default_locale" => "en",
    "locales" => %{
      "en" => %{
        "subject" => "Your receipt, {{ user.props.first_name }}",
        "html" => "<p>Thanks for your order of {{ vars.amount | money: \"USD\" }}.</p>"
      }
    }
  }

  def content_example, do: @content

  def example(over \\ %{}),
    do:
      Map.merge(
        %{
          id: @tpl,
          project_id: @prj,
          key: "receipt",
          name: "Receipt",
          channel: "email",
          category: "transactional",
          topic: nil,
          source: "stored",
          repo_paths: nil,
          vars_schema: %{
            "type" => "object",
            "properties" => %{"amount" => %{"type" => "integer"}},
            "required" => ["amount"]
          },
          current_version: 1,
          version: nil,
          created_at: @at,
          updated_at: @at
        },
        over
      )

  def version_example,
    do: %{
      version: 1,
      content: @content,
      compiled: %{
        "default_locale" => "en",
        "locales" => %{
          "en" => Map.put(@content["locales"]["en"], "format", "html")
        },
        "flags" => [],
        "warnings" => []
      },
      commit: nil,
      warnings: [],
      created_by: "mem_01h455vb4pex5vsknk084sn02q",
      created_at: @at
    }

  # an env of the target's project (templates are project level; previews read one env's users and config)
  def env_of(project_id, env_id) do
    case Ket.Tenancy.get_environment(env_id || "") do
      %{project_id: ^project_id, deleted_at: nil} = env -> {:ok, env}
      _ -> {:error, Ket.Error.new(:not_found, "environment not found", %{field: "env_id"})}
    end
  rescue
    _ -> {:error, Ket.Error.new(:not_found, "environment not found", %{field: "env_id"})}
  end
end

defmodule Ket.Ops.Messaging.TemplatesCreate do
  @moduledoc "Op `templates.create` (05 §11.5)."

  alias Ket.Messaging.{Template, Templates}
  alias Ket.Ops.Messaging.{Schemas, TemplateView}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "TemplatesCreateInput",
      type: :object,
      properties: %{
        project_id: Schemas.project_id(),
        key: %Schema{type: :string, pattern: "^[a-z0-9][a-z0-9_.-]{0,63}$"},
        name: %Schema{type: :string, minLength: 1, maxLength: 200},
        channel: %Schema{type: :string, enum: Template.channels()},
        category: %Schema{type: :string, enum: Template.categories()},
        topic: %Schema{type: :string, description: "subscription topic key (marketing)"},
        source: %Schema{type: :string, enum: ~w(stored repo), description: "default stored"},
        repo_paths: TemplateView.repo_paths(),
        vars_schema: TemplateView.vars_schema(),
        content: TemplateView.content()
      },
      required: [:project_id, :key, :name, :channel, :category],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "templates.create",
    summary: "Create a message template",
    description: """
    Creates a message template (email, in_app, webhook, slack, discord) with a category (marketing,
    transactional, operational). source stored keeps content in Ket (each save a version); source repo points
    repo_paths at files in the project's git repo, resolved at each env's deployed commit. Content is Liquid
    (with MJML, HTML or a React email in TSX for email) over the script ctx namespace: user, traits, event, vars, nodes, journey, flags,
    offers, project, env, config, message, ket, locale, now, tz. Every output is HTML-escaped (| raw opts out).
    The save is validated (template_invalid lists errors per locale and part): Liquid parses, MJML compiles,
    variables exist and match vars_schema, marketing email prints {{ ket.unsubscribe_url }} and
    {{ ket.postal_address }}.
    """,
    permission: "messaging:write",
    scope: :project,
    input: Input,
    output: TemplateView,
    http: {:post, "/api/v1/projects/:project_id/templates"},
    risk: :write,
    toolset: :messaging,
    undo: {:inverse, "templates.archive"},
    examples: [
      %{
        input: %{
          project_id: TemplateView.prj_example(),
          key: "receipt",
          name: "Receipt",
          channel: "email",
          category: "transactional",
          vars_schema: TemplateView.example().vars_schema,
          content: TemplateView.content_example()
        },
        output: TemplateView.example(),
        note: "a transactional email"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    attrs =
      input
      |> Ket.Op.params()
      |> Map.delete(:project_id)
      |> Map.new(fn {k, v} -> {k, Schemas.plain(v)} end)

    with {:ok, t} <- Templates.create(opts[:target], actor.id, attrs),
         do: {:ok, TemplateView.render(t)}
  end
end

defmodule Ket.Ops.Messaging.TemplatesUpdate do
  @moduledoc "Op `templates.update` (05 §11.5)."

  alias Ket.Messaging.{Template, Templates}
  alias Ket.Ops.Messaging.{Schemas, TemplateView}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "TemplatesUpdateInput",
      type: :object,
      properties: %{
        project_id: Schemas.project_id(),
        key: %Schema{type: :string, description: "template key or `tpl_` id"},
        name: %Schema{type: :string, minLength: 1, maxLength: 200},
        category: %Schema{type: :string, enum: Template.categories()},
        topic: %Schema{type: :string, nullable: true, description: "topic key; null clears"},
        repo_paths: TemplateView.repo_paths(),
        vars_schema: TemplateView.vars_schema(),
        content: TemplateView.content()
      },
      required: [:project_id, :key],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "templates.update",
    summary: "Change a message template or save a new version",
    description: """
    Changes a template's name, category, topic, vars_schema or (repo) repo_paths; content (stored templates)
    saves a new immutable version that becomes current. Omitted fields are kept; key, channel and source are
    fixed. Every change is validated like templates.validate (template_invalid with the errors per locale and
    part). Journeys pin a stored version at publish; repo templates change with the env's deploys instead.
    """,
    permission: "messaging:write",
    scope: :project,
    input: Input,
    output: TemplateView,
    http: {:patch, "/api/v1/projects/:project_id/templates/:key"},
    risk: :write,
    toolset: :messaging,
    examples: [
      %{
        input: %{
          project_id: TemplateView.prj_example(),
          key: "receipt",
          content: TemplateView.content_example()
        },
        output: TemplateView.example(%{current_version: 2}),
        note: "save a new version"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    attrs =
      input
      |> Ket.Op.params()
      |> Map.drop([:project_id, :key])
      |> Map.new(fn {k, v} -> {k, Schemas.plain(v)} end)

    with {:ok, old} <- Templates.get(opts[:target].project_id, input.key),
         {:ok, t} <- Templates.update(opts[:target], actor.id, input.key, attrs) do
      changes =
        for k <- [:name, :category, :vars_schema, :repo_paths, :current_version, :topic_id],
            Map.get(old, k) != Map.get(t, k),
            into: %{},
            do: {k, [Map.get(old, k), Map.get(t, k)]}

      {:ok, TemplateView.render(t), changes}
    end
  end
end

defmodule Ket.Ops.Messaging.TemplatesGet do
  @moduledoc "Op `templates.get` (05 §11.5)."

  alias Ket.Messaging.Templates
  alias Ket.Ops.Messaging.{Schemas, TemplateView}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "TemplatesGetInput",
      type: :object,
      properties: %{
        project_id: Schemas.project_id(),
        key: %Schema{type: :string, description: "template key or `tpl_` id"},
        version: %Schema{type: :integer, minimum: 1, description: "default: the current one"},
        env_id: %Schema{
          type: :string,
          description: "repo templates: the version this env's deployed commit holds"
        }
      },
      required: [:project_id, :key],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "templates.get",
    summary: "Read a message template with its content",
    description: """
    Reads a template and one version: its content (stored: the editable parts per locale; repo: the commit and
    blob ids) and compiled parts (MJML already HTML, Liquid kept; what is sent), the flags it reads and save-time
    warnings. Default: the current version; version picks another; for a repo template env_id picks the version
    that env's deployed commit holds. version is null before a stored template's first save.
    """,
    permission: "messaging:read",
    scope: :project,
    input: Input,
    output: TemplateView,
    http: {:get, "/api/v1/projects/:project_id/templates/:key"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{project_id: TemplateView.prj_example(), key: "receipt"},
        output: TemplateView.example(%{version: TemplateView.version_example()}),
        note: "the current version"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    pid = opts[:target].project_id

    with {:ok, t} <- Templates.get(pid, input.key),
         {:ok, v} <- pick(t, pid, input) do
      {:ok, TemplateView.render(t, v)}
    end
  end

  defp pick(t, pid, %{env_id: env_id} = input) when is_binary(env_id) do
    with {:ok, env} <- TemplateView.env_of(pid, env_id),
         do: Templates.resolve(t, env, version: input.version)
  end

  defp pick(t, _pid, %{version: n}) when is_integer(n), do: Templates.version(t, n)
  defp pick(%{current_version: 0}, _pid, _input), do: {:ok, nil}
  defp pick(t, _pid, _input), do: Templates.version(t, t.current_version)
end

defmodule Ket.Ops.Messaging.TemplatesList do
  @moduledoc "Op `templates.list` (05 §11.5)."

  alias Ket.Messaging.{Template, Templates}
  alias Ket.Ops.Messaging.{Schemas, TemplateView}
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "TemplatesListInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          project_id: Schemas.project_id(),
          channel: %Schema{type: :string, enum: Template.channels()},
          category: %Schema{type: :string, enum: Template.categories()},
          source: %Schema{type: :string, enum: ~w(stored repo)}
        }),
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "TemplatesListOutput",
      type: :object,
      properties: %{templates: %Schema{type: :array, items: TemplateView}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "templates.list",
    summary: "List message templates",
    description: """
    Lists the project's live message templates by key (without content; templates.get reads a version). Filters:
    channel, category, source (stored or repo). limit per page (default 50; pass next as after).
    """,
    permission: "messaging:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/templates"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{project_id: TemplateView.prj_example(), channel: "email"},
        output: %{templates: [TemplateView.example()], next: nil},
        note: "email templates"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    filters = Map.take(input, [:channel, :category, :source])

    with {:ok, {ts, next}} <- Templates.page(opts[:target].project_id, filters, Page.opts(input)),
         do: {:ok, %{templates: Enum.map(ts, &TemplateView.render/1), next: next}}
  end
end

defmodule Ket.Ops.Messaging.TemplatesVersions do
  @moduledoc "Op `templates.versions` (05 §11.5)."

  alias Ket.Messaging.Templates
  alias Ket.Ops.Messaging.{Schemas, TemplateView}
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "TemplatesVersionsInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          project_id: Schemas.project_id(),
          key: %Schema{type: :string, description: "template key or `tpl_` id"}
        }),
      required: [:project_id, :key],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "TemplatesVersionsOutput",
      type: :object,
      properties: %{
        versions: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              version: %Schema{type: :integer},
              commit: %Schema{type: :string, nullable: true},
              warnings: %Schema{type: :array, items: %Schema{type: :string}},
              created_by: %Schema{type: :string},
              created_at: %Schema{type: :string, format: :"date-time"}
            }
          }
        },
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "templates.versions",
    summary: "List a template's versions",
    description: """
    Lists a template's immutable versions, newest first: who saved them (a member, or git:<commit> for repo
    templates, one version per distinct set of files an env deployed), the commit, save-time warnings. Read one
    with templates.get version. limit per page (default 50, max 100; pass next as after).
    """,
    permission: "messaging:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/templates/:key/versions"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{project_id: TemplateView.prj_example(), key: "receipt"},
        output: %{
          versions: [TemplateView.version_example() |> Map.drop([:content, :compiled])],
          next: nil
        },
        note: "one version"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, t} <- Templates.get(opts[:target].project_id, input.key) do
      {vs, next} = Templates.versions(t, Page.opts(input))
      {:ok, %{versions: Enum.map(vs, &TemplateView.summary/1), next: next}}
    end
  end
end

defmodule Ket.Ops.Messaging.TemplatesArchive do
  @moduledoc "Op `templates.archive` (05 §11.5)."

  alias Ket.Messaging.Templates
  alias Ket.Ops.Messaging.{Schemas, TemplateView}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "TemplatesArchiveInput",
      type: :object,
      properties: %{
        project_id: Schemas.project_id(),
        key: %Schema{type: :string, description: "template key or `tpl_` id"}
      },
      required: [:project_id, :key],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "templates.archive",
    summary: "Archive a message template",
    description: """
    Archives a template: it no longer sends (journeys, broadcasts and messages.send using it fail with
    not_found) and leaves templates.list; its versions stay for the delivery log. The key becomes free for a new
    template.
    """,
    permission: "messaging:write",
    scope: :project,
    input: Input,
    output: TemplateView,
    http: {:delete, "/api/v1/projects/:project_id/templates/:key"},
    risk: :destructive,
    confirm: :destructive,
    toolset: :messaging,
    examples: [
      %{
        input: %{project_id: TemplateView.prj_example(), key: "receipt"},
        output: TemplateView.example(%{key: "receipt~archived-1772359200000"}),
        note: "archive"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, t} <- Templates.archive(opts[:target], input.key),
         do: {:ok, TemplateView.render(t), %{archived: [nil, input.key]}}
  end
end

defmodule Ket.Ops.Messaging.TemplatesValidate do
  @moduledoc "Op `templates.validate` (05 §11.5)."

  alias Ket.Messaging.{Template, Templates}
  alias Ket.Ops.Messaging.{Schemas, TemplateView}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "TemplatesValidateInput",
      type: :object,
      properties: %{
        project_id: Schemas.project_id(),
        key: %Schema{
          type: :string,
          description: "an existing template: its channel, category and vars_schema apply"
        },
        channel: %Schema{type: :string, enum: Template.channels()},
        category: %Schema{type: :string, enum: Template.categories()},
        vars_schema: TemplateView.vars_schema(),
        content: TemplateView.content()
      },
      required: [:project_id, :content],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "TemplatesValidateOutput",
      type: :object,
      properties: %{
        valid: %Schema{type: :boolean},
        errors: %Schema{type: :array, items: TemplateView.error_item()},
        warnings: %Schema{type: :array, items: %Schema{type: :string}},
        flags: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "flag keys the content reads"
        },
        mjml: %Schema{type: :boolean, description: "MJML is available on this server"},
        compiled: %Schema{
          type: :object,
          nullable: true,
          additionalProperties: true,
          description:
            "when valid: {default_locale, locales: {<locale>: parts as sent}}: MJML and React (tsx) " <>
              "bodies compiled to html and text with their Liquid kept, plus format and render"
        }
      }
    })
  end

  use Ket.Op,
    name: "templates.validate",
    summary: "Check template content without saving",
    description: """
    Runs the save-time checks on content without saving it (the editor's markers and Compile button): Liquid
    parses, MJML compiles, a React email (tsx) compiles on the server and renders once, every variable is in the
    namespace and vars_schema, marketing email has the unsubscribe link and postal address. Pass key to check
    against an existing template, or channel and category. Returns valid, errors per locale and part (tsx errors
    carry line and column), warnings, the flags read and the compiled parts (the HTML output).
    """,
    permission: "messaging:write",
    scope: :project,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/projects/:project_id/template-validations"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{
          project_id: TemplateView.prj_example(),
          channel: "email",
          category: "transactional",
          content: TemplateView.content_example()
        },
        output: %{valid: true, errors: [], warnings: [], flags: [], mjml: true},
        note: "valid content"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, t} <- shape(opts[:target].project_id, input) do
      content = Schemas.plain(input.content)

      Templates.validate(t, content)
    end
  end

  defp shape(pid, %{key: key} = input) when is_binary(key) do
    with {:ok, t} <- Templates.get(pid, key),
         do: {:ok, %{t | vars_schema: schema(input) || t.vars_schema}}
  end

  defp shape(pid, %{channel: ch, category: cat} = input) when is_binary(ch) and is_binary(cat),
    do:
      {:ok,
       %Template{
         project_id: pid,
         channel: ch,
         category: cat,
         vars_schema: schema(input) || %{}
       }}

  defp shape(_pid, _input),
    do:
      {:error,
       Ket.Error.new(:invalid_input, "pass key, or channel and category", %{field: "key"})}

  defp schema(%{vars_schema: s}) when s != nil, do: Schemas.plain(s)
  defp schema(_), do: nil
end

defmodule Ket.Ops.Messaging.TemplatesCapabilities do
  @moduledoc "Op `templates.capabilities` (05 §11.5)."

  alias Ket.Messaging.Templates
  alias Ket.Ops.Messaging.{Schemas, TemplateView}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "TemplatesCapabilitiesInput",
      type: :object,
      properties: %{project_id: Schemas.project_id()},
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "TemplatesCapabilitiesOutput",
      type: :object,
      properties: %{
        mjml: %Schema{
          type: :boolean,
          description: "false: MJML templates are refused (mjml_unavailable)"
        },
        filters: %Schema{type: :array, items: %Schema{type: :string}},
        namespace: %Schema{
          type: :object,
          additionalProperties: true,
          description: "the variables templates see: root name to its known keys"
        },
        channels: %Schema{type: :array, items: %Schema{type: :string}},
        parts: %Schema{
          type: :object,
          additionalProperties: true,
          description: "content parts per channel"
        }
      }
    })
  end

  use Ket.Op,
    name: "templates.capabilities",
    summary: "What message templates can use here",
    description: """
    What template content may use on this server: whether MJML is available (else only raw HTML email bodies),
    the Liquid filters (Ket's date, money, number, json, utm, track_link, notrack, raw plus the standard ones),
    the variable namespace with its known keys (for completion) and the content parts per channel.
    """,
    permission: "messaging:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/template-capabilities"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{project_id: TemplateView.prj_example()},
        output: %{
          mjml: true,
          filters: ~w(date money number json utm track_link notrack raw upcase),
          namespace: %{
            "user" => ~w(id props),
            "ket" => ~w(unsubscribe_url preferences_url postal_address referral_url)
          },
          channels: ~w(email in_app webhook slack discord),
          parts: %{"email" => ~w(subject preheader mjml html text)}
        },
        note: "MJML available"
      }
    ]

  @impl true
  def run(_actor, _input, _opts), do: {:ok, Templates.capabilities()}
end

defmodule Ket.Ops.Messaging.TemplatePreview do
  @moduledoc false
  # the shared input and rendering of templates.render_preview and templates.send_test
  alias Ket.{Error, Git, Tenancy}
  alias Ket.Git.Store
  alias Ket.Messaging.Templates
  alias Ket.Ops.Messaging.Schemas
  alias OpenApiSpex.Schema

  def fields,
    do: %{
      env_id: Schemas.env_id(),
      key: %Schema{type: :string, description: "template key or `tpl_` id"},
      user_id: %Schema{type: :string, description: "`usr_` id of the user to render for"},
      app_id: %Schema{type: :string, description: "or the user's app id"},
      locale: %Schema{type: :string, maxLength: 35},
      vars: %Schema{type: :object, additionalProperties: true, description: "sample vars"},
      event: %Schema{
        type: :object,
        additionalProperties: true,
        description: "sample trigger event {name, ts, props}"
      },
      version: %Schema{type: :integer, minimum: 1},
      ref: %Schema{
        type: :string,
        description: "repo templates: a branch, tag or commit to render instead"
      },
      content: %Schema{
        type: :object,
        additionalProperties: true,
        description: "unsaved content to render (the editor's live preview)"
      }
    }

  def input(env, input) do
    user =
      cond do
        is_binary(input.app_id) -> Ket.ID.derive_user(env.id, :app_user, input.app_id)
        is_binary(input.user_id) -> input.user_id
        true -> nil
      end

    base = %{
      vars: Schemas.plain(input.vars || %{}),
      event: Schemas.plain(input.event),
      locale: input.locale
    }

    if user, do: Map.put(base, :user_id, user), else: base
  end

  def opts(actor, t, env, input) do
    with {:ok, commit} <- commit(actor, t, env, input.ref) do
      {:ok,
       [
         version: input.version,
         commit: commit,
         content: input.content && Schemas.plain(input.content)
       ]
       |> Enum.reject(fn {_, v} -> is_nil(v) end)}
    end
  end

  defp commit(_actor, _t, _env, nil), do: {:ok, nil}

  defp commit(actor, %{source: "repo"}, env, ref) do
    project = Tenancy.get_project(env.project_id)

    with %{} = repo <- Store.get_repo(env.project_id),
         {:ok, sha} <- Git.resolve(actor, project, repo, ref) do
      {:ok, sha}
    else
      _ -> {:error, Error.new(:not_found, "ref #{inspect(ref)} not found", %{field: "ref"})}
    end
  end

  defp commit(_actor, _t, _env, _ref),
    do: {:error, Error.new(:invalid_input, "ref is for repo templates", %{field: "ref"})}

  def check_user(%{user_id: id}) when is_binary(id) do
    if Ket.ID.decode(id, "usr") == :error,
      do: {:error, Error.new(:invalid_input, "user_id must be a usr_ id", %{field: "user_id"})},
      else: :ok
  end

  def check_user(_), do: :ok

  def get(project_id, key), do: Templates.get(project_id, key)
end

defmodule Ket.Ops.Messaging.TemplatesRenderPreview do
  @moduledoc "Op `templates.render_preview` (05 §11.5)."

  alias Ket.Messaging.Templates
  alias Ket.Ops.Messaging.{Schemas, TemplatePreview, TemplateView}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "TemplatesRenderPreviewInput",
      type: :object,
      properties: TemplatePreview.fields(),
      required: [:env_id, :key],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "TemplatesRenderPreviewOutput",
      type: :object,
      properties: %{
        version: %Schema{type: :integer, description: "0 for unsaved content"},
        locale: %Schema{type: :string},
        subject: %Schema{type: :string, nullable: true},
        preheader: %Schema{type: :string, nullable: true},
        html: %Schema{type: :string, nullable: true},
        text: %Schema{type: :string, nullable: true},
        data: %Schema{
          nullable: true,
          description: "json bodies (webhook, in_app): the rendered value"
        },
        headers: %Schema{type: :object, additionalProperties: true},
        errors: %Schema{
          type: :array,
          items: TemplateView.error_item(),
          description:
            "unknown variables and render errors; the parts are then rendered leniently"
        },
        unknown_vars: %Schema{type: :integer}
      }
    })
  end

  use Ket.Op,
    name: "templates.render_preview",
    summary: "Render a message template for a user",
    description: """
    Renders a template as one user of the environment would get it (user_id or app_id; else a sample user with
    no data), with sample vars and event, in a locale (default: the user's $locale, else the template default).
    Default: the version the env sends; version picks one; ref renders a repo template from a branch, tag or
    commit; content renders unsaved content. Unknown variables are errors here (in sends they render empty).
    Click tracking is not applied. Nothing is sent or recorded.
    """,
    permission: "messaging:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/templates/:key/preview"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{
          env_id: Schemas.env_example(),
          key: "receipt",
          app_id: "user-42",
          vars: %{"amount" => 4200}
        },
        output: %{
          version: 1,
          locale: "en",
          subject: "Your receipt, Ada",
          preheader: nil,
          html: "<p>Thanks for your order of $42.00.</p>",
          text: "Thanks for your order of $42.00.",
          data: nil,
          headers: %{},
          errors: [],
          unknown_vars: 0
        },
        note: "a receipt for one user"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    env = opts[:target].env

    with {:ok, t} <- TemplatePreview.get(env.project_id, input.key),
         :ok <- TemplatePreview.check_user(input),
         {:ok, popts} <- TemplatePreview.opts(actor, t, env, input),
         {:ok, p} <- Templates.preview(t, env, TemplatePreview.input(env, input), popts) do
      m = p.message

      {:ok,
       %{
         version: p.version,
         locale: m["locale"],
         subject: m["subject"],
         preheader: m["preheader"],
         html: m["html"],
         text: m["text"],
         data: m["data"],
         headers: m["headers"] || %{},
         errors: p.errors,
         unknown_vars: m["unknown_vars"] || 0
       }, :unchanged}
    end
  end
end

defmodule Ket.Ops.Messaging.TemplatesSendTest do
  @moduledoc "Op `templates.send_test` (05 §11.5)."

  alias Ket.Error
  alias Ket.Messaging.Templates
  alias Ket.Ops.Messaging.{Schemas, TemplatePreview}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "TemplatesSendTestInput",
      type: :object,
      properties:
        Map.merge(TemplatePreview.fields(), %{
          connection_id: %Schema{
            type: :string,
            description: "`chn_` id (default: the env's default connection)"
          }
        }),
      required: [:env_id, :key],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "TemplatesSendTestOutput",
      type: :object,
      properties: %{
        ok: %Schema{type: :boolean},
        to: %Schema{type: :string, nullable: true, description: "email: the member's own address"},
        provider_message_id: %Schema{type: :string, nullable: true},
        error: %Schema{type: :string, nullable: true}
      }
    })
  end

  use Ket.Op,
    name: "templates.send_test",
    summary: "Send a template test to yourself",
    description: """
    Renders the template like templates.render_preview (same inputs; unknown variables refuse the send) and sends
    it once, subject prefixed [Test]: email only to the calling member's own address, webhook/Slack/Discord to
    the connection's target. Outside the send pipeline and the delivery log; in_app templates have no test send.
    Needs a member (or an agent acting for one).
    """,
    permission: "messaging:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/templates/:key/test"},
    risk: :egress,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), key: "receipt", vars: %{"amount" => 4200}},
        output: %{
          ok: true,
          to: "me@example.com",
          provider_message_id: "b7bc2f4a-e38e-4336-af7d-e6c392c2f817",
          error: nil
        },
        note: "a test email to me"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    env = opts[:target].env

    with {:ok, t} <- TemplatePreview.get(env.project_id, input.key),
         :ok <- TemplatePreview.check_user(input),
         {:ok, to} <- recipient(actor, t),
         {:ok, popts} <- TemplatePreview.opts(actor, t, env, input),
         {:ok, out} <-
           Templates.send_test(
             t,
             env,
             to,
             TemplatePreview.input(env, input),
             popts ++ [connection_id: input.connection_id]
           ) do
      {:ok, Map.put(out, :to, to), :unchanged}
    end
  end

  @doc false
  # only the member's own address (an agent sends to the member it acts for); also broadcasts.send_test
  def recipient(_actor, %{channel: ch}) when ch != "email", do: {:ok, nil}

  def recipient(actor, _t) do
    id = if actor.kind == :member, do: actor.id, else: actor.on_behalf_of

    case is_binary(id) && Ket.Tenancy.get_member(id) do
      %{email: email} when is_binary(email) ->
        {:ok, email}

      _ ->
        {:error,
         Error.new(
           :invalid_input,
           "a test email goes to a member's own address; call it as a member"
         )}
    end
  end
end
