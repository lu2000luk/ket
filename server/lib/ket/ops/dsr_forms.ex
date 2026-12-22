defmodule Ket.Ops.DsrForms.Schemas do
  @moduledoc false
  # shared schemas of the data request form Ops (14 §14, §21)

  alias Ket.Compliance.{DSR, Jurisdictions}
  alias Ket.DataRequests.{Copy, Definition, Form, Forms}
  alias OpenApiSpex.Schema

  @env "env_01h455vb4pex5vsknk084sn02q"
  @dsf "dsf_01h455vb4pex5vsknk084sn02q"
  @kinds Definition.identity_kinds() ++ Definition.custom_kinds()

  @doc false
  def ids, do: %{env: @env, form: @dsf}

  @doc false
  def env_id, do: %Schema{type: :string, description: "Environment id (`env_...`)"}

  @doc false
  def form_ref,
    do: %Schema{type: :string, maxLength: 64, description: "the form's `dsf_` id or slug"}

  @doc false
  def ref_input(title, more \\ %{}, required \\ []) do
    %{
      title: title,
      type: :object,
      properties: Map.merge(%{env_id: env_id(), id: form_ref()}, more),
      required: [:env_id, :id] ++ required,
      additionalProperties: false
    }
  end

  defp object(props, required \\ [], description \\ nil),
    do: %Schema{
      type: :object,
      properties: props,
      required: required,
      additionalProperties: false,
      description: description
    }

  defp list(items, max, description),
    do: %Schema{type: :array, items: items, maxItems: max, description: description}

  defp enum(values, description \\ nil),
    do: %Schema{type: :string, enum: values, description: description}

  defp int(min, max, description \\ nil),
    do: %Schema{type: :integer, minimum: min, maximum: max, description: description}

  defp bool(description \\ nil), do: %Schema{type: :boolean, description: description}

  defp texts(max, description),
    do: %Schema{
      type: :object,
      additionalProperties: %Schema{type: :string, maxLength: max},
      description: description <> ", `{locale: text}`"
    }

  @doc false
  # the parts a member edits, the same for create and update
  def parts do
    jurisdictions = Jurisdictions.names()

    %{
      request_types:
        list(
          object(
            %{
              type: enum(DSR.types()),
              enabled: bool("default true, false for appeal and manual"),
              label: texts(200, "replaces the default label"),
              help: texts(2_000, "shown under the type"),
              jurisdictions:
                list(
                  enum(jurisdictions),
                  20,
                  "offered only there; default ccpa and us_state for the two opt-outs, else everywhere"
                ),
              email:
                enum(
                  ~w(link code off),
                  "the email check of this type instead of verification.email; default off for opt_out_sale"
                ),
              auto_create:
                bool(
                  "file the request without a member; default true, false for erase and rectify"
                )
            },
            [:type]
          ),
          20,
          "the requests people can make, in order"
        ),
      fields:
        list(
          object(
            %{
              key: %Schema{type: :string, pattern: "^[a-z][a-z0-9_]{0,39}$"},
              kind:
                enum(
                  @kinds,
                  "email, app_user_id, account_id and phone identify the person (key = kind)"
                ),
              label: texts(200, "the label"),
              help: texts(2_000, "shown under the field"),
              required: bool(),
              types: list(enum(DSR.types()), 20, "asked only for these request types"),
              options:
                list(
                  object(
                    %{
                      value: %Schema{type: :string, minLength: 1, maxLength: 200},
                      label: texts(200, "the label")
                    },
                    [:value]
                  ),
                  200,
                  "select and multi_select"
                ),
              maps_to: %Schema{
                type: :string,
                maxLength: 200,
                nullable: true,
                description:
                  "the profile property a rectify request sets to the answer (e.g. $email), or `reference` for the " <>
                    "request's reference"
              }
            },
            [:key, :kind]
          ),
          50,
          "the fields, in order"
        ),
      verification:
        object(
          %{
            email: enum(~w(link code off), "default link"),
            user_token:
              enum(~w(off optional required), "accept the app's signed user token; default off"),
            manual: bool("a member looks at every submission; default false"),
            link_ttl_s: int(300, 604_800, "default 86400"),
            code_ttl_s: int(60, 86_400, "default 900"),
            code_attempts: int(1, 20, "default 5"),
            expires_s: int(3_600, 2_592_000, "an unconfirmed submission expires; default 604800")
          },
          [],
          "how a requester proves who they are"
        ),
      jurisdictions:
        object(
          %{
            selector:
              enum(
                ~w(ask geo fixed),
                "geo (default) preselects from the request's location and stays editable"
              ),
            fixed: enum(jurisdictions, "for selector fixed"),
            enabled: list(enum(jurisdictions), 20, "the ones offered; default all"),
            notes: %Schema{
              type: :object,
              additionalProperties: texts(20_000, "markdown"),
              description: "a note per jurisdiction: `{jurisdiction: {locale: markdown}}`"
            },
            deadlines: %Schema{
              type: :object,
              description:
                "days instead of the built-in ones: `{type: {jurisdiction: {days: 15, business: true}}}`",
              additionalProperties: %Schema{
                type: :object,
                additionalProperties: object(%{days: int(1, 365), business: bool()}, [:days])
              }
            }
          },
          [],
          "where requesters live"
        ),
      content: %Schema{
        type: :object,
        description:
          "texts per locale over the built-in English ones: `{locale: {strings: {key: text}, emails: {kind: " <>
            "{subject, body}}}}`. String keys: title, intro_md, legal_md, success_md, closed_md, submit, field.<key>, " <>
            "type.<type>, …; email kinds: #{Enum.join(Enum.sort(Copy.email_kinds()), ", ")} (Liquid)",
        additionalProperties:
          object(%{
            strings: %Schema{
              type: :object,
              additionalProperties: %Schema{type: :string, maxLength: 50_000}
            },
            emails: %Schema{
              type: :object,
              properties:
                Map.new(
                  ~w(verify received accepted needs_info rejected completed export_ready export_code)a,
                  &{&1,
                   object(%{
                     subject: %Schema{type: :string, maxLength: 500},
                     body: %Schema{type: :string, maxLength: 50_000}
                   })}
                ),
              additionalProperties: false
            }
          })
      },
      locales:
        list(
          %Schema{type: :string, pattern: "^[a-z]{2,3}(-[A-Za-z0-9]{2,8})*$"},
          50,
          "the first is the default; default [\"en\"]"
        ),
      theme:
        object(
          %{
            scheme: enum(~w(auto light dark), "default auto: the visitor's system"),
            accent: %Schema{type: :string, maxLength: 7, description: "`#rrggbb`"},
            background: %Schema{
              type: :string,
              maxLength: 7,
              description: "`#rrggbb`; the other scheme and every other color are derived"
            },
            contrast: int(0, 100, "default 30"),
            logo: %Schema{
              type: :string,
              maxLength: 512,
              description: "a content-addressed icon (`/api/v1/icons/…`)"
            },
            logo_data: %Schema{
              type: :string,
              writeOnly: true,
              maxLength: div(Ket.Icons.max_bytes() * 4, 3) + 100,
              description: "a new logo: base64 PNG, WebP or SVG, at most 256 KB; stored as `logo`"
            },
            radius: int(0, 32, "px"),
            font: %Schema{type: :string, maxLength: 200, description: "a CSS font-family list"}
          },
          [],
          "the look of the page and the widget"
        ),
      protection:
        object(
          %{
            captcha:
              object(%{
                integration: %Schema{
                  type: :string,
                  maxLength: 120,
                  nullable: true,
                  description: "name of a cap integration"
                },
                mode:
                  enum(
                    ~w(off suspicious always),
                    "default suspicious once an integration is named"
                  )
              }),
            rate:
              object(
                %{
                  ip_per_hour: int(1, 10_000, "default 5"),
                  ip_per_day: int(1, 100_000, "default 20"),
                  subject_open: int(1, 1_000, "confirmed open submissions per person; default 3"),
                  subject_per_30_days: int(1, 10_000, "confirmed ones; default 10"),
                  form_per_hour: int(1, 1_000_000, "default 500; above it dsr.form_flood fires"),
                  emails_per_submission: int(1, 100, "default 3"),
                  emails_per_address_day: int(1, 1_000, "default 10")
                },
                [],
                "submission limits"
              ),
            allowed_origins:
              list(
                %Schema{type: :string, pattern: "^https?://[^/\\s]+$", maxLength: 300},
                50,
                "sites that may embed the form, e.g. https://example.com"
              ),
            min_fill_s: int(0, 60, "faster submissions are spam; default 3"),
            form_ttl_s: int(300, 604_800, "a loaded form can be sent this long; default 86400"),
            max_answer_bytes: int(1_024, 1_048_576, "default 65536"),
            max_file_bytes: int(1_024, 104_857_600, "default 10485760"),
            max_files: int(0, 20, "default 3"),
            max_downloads: int(1, 100, "downloads of one export; default 5"),
            download_link_ttl_s:
              int(60, 86_400, "the zip's link after link and code were given; default 900")
          },
          [],
          "abuse limits"
        ),
      routing:
        object(
          %{
            notify:
              list(
                object(
                  %{
                    integration: %Schema{type: :string, minLength: 1, maxLength: 120},
                    on: list(enum(~w(verified needs_review)), 2, "default needs_review")
                  },
                  [:integration]
                ),
                20,
                "notification integrations told about submissions a member must decide"
              ),
            auto_create: bool("false: a member accepts every submission; default true"),
            assignee_member_id: %Schema{type: :string, maxLength: 64, nullable: true}
          },
          [],
          "who hears about submissions"
        )
    }
  end

  @doc false
  def head,
    do: %{
      name: %Schema{type: :string, minLength: 1, maxLength: 120},
      slug: %Schema{
        type: :string,
        minLength: 1,
        maxLength: 64,
        description:
          "the last part of the public address: lowercase letters, digits and dashes, unique in the project"
      }
    }

  defp summary_props do
    time = %Schema{type: :string, format: :"date-time", nullable: true}

    %{
      id: %Schema{type: :string, description: "`dsf_` id"},
      env_id: %Schema{type: :string},
      slug: %Schema{type: :string},
      name: %Schema{type: :string},
      status: %Schema{type: :string, enum: ~w(draft published closed)},
      version: %Schema{
        type: :integer,
        description: "the published version, 0 before the first publish"
      },
      unpublished_changes: bool("the draft differs from the published version"),
      url: %Schema{
        type: :string,
        description: "the public address; `.json` after it is the published definition"
      },
      created_by: %Schema{type: :string},
      published_at: time,
      inserted_at: time,
      updated_at: time
    }
  end

  @doc false
  def summary do
    count = %Schema{type: :integer, minimum: 0}

    %Schema{
      type: :object,
      properties:
        Map.put(summary_props(), :submissions, %Schema{
          type: :object,
          description: "submissions of the last 30 days by status",
          additionalProperties: count
        })
    }
  end

  @doc false
  def form do
    open = fn _ -> %Schema{type: :object, additionalProperties: true} end

    parts =
      parts()
      |> Map.new(fn {k, %{type: type, description: d}} ->
        s = open.(k)

        {k,
         if(type == :array,
           do: %Schema{type: :array, items: item(k, s), description: d},
           else: %{s | description: d}
         )}
      end)

    %{
      title: "DataRequestForm",
      type: :object,
      description: "a data request form: the draft with every default filled in",
      properties:
        summary_props()
        |> Map.merge(parts)
        |> Map.put(:missing, %Schema{
          type: :object,
          additionalProperties: %Schema{type: :array, items: %Schema{type: :string}},
          description: "texts a locale leaves to a fallback: `{locale: [key]}`"
        })
        |> Map.put(:problems, %Schema{
          type: :array,
          description: "what stops the draft from being published",
          items: problem()
        })
    }
  end

  defp item(:locales, _), do: %Schema{type: :string}
  defp item(_, s), do: s

  @doc false
  def problem,
    do: %Schema{
      type: :object,
      properties: %{code: %Schema{type: :string}, message: %Schema{type: :string}}
    }

  @doc false
  def summary(%Form{} = f) do
    f
    |> Map.take([
      :id,
      :env_id,
      :slug,
      :name,
      :status,
      :version,
      :created_by,
      :published_at,
      :inserted_at,
      :updated_at
    ])
    |> Map.merge(%{
      url: Forms.url(f),
      unpublished_changes: f.published != nil and f.published != Definition.freeze(f)
    })
  end

  @doc false
  def view(%Form{} = f) do
    f
    |> summary()
    |> Map.merge(Map.take(f, Definition.parts()))
    |> Map.merge(%{missing: Definition.missing(f), problems: Definition.publish_problems(f)})
  end

  @doc false
  def summary_example,
    do: %{
      id: @dsf,
      env_id: @env,
      slug: "privacy",
      name: "Privacy requests",
      status: "published",
      version: 2,
      unpublished_changes: false,
      url: "https://ket.example.com/p/v1/dsr/acme/shop/privacy",
      created_by: "mem_01h455vb4pex5vsknk084sn02q",
      published_at: "2026-12-10T10:00:00.000000Z",
      inserted_at: "2026-12-01T10:00:00.000000Z",
      updated_at: "2026-12-10T10:00:00.000000Z"
    }

  @doc false
  def example(overrides \\ %{}) do
    parts =
      Definition.new(%{
        "request_types" => [
          %{"type" => "access"},
          %{"type" => "erase"},
          %{"type" => "opt_out_sale"}
        ],
        "fields" => [%{"key" => "email", "kind" => "email", "required" => true}]
      })

    summary_example()
    |> Map.merge(Map.new(Definition.parts(), &{&1, parts[Atom.to_string(&1)]}))
    |> Map.merge(%{missing: %{}, problems: []})
    |> Map.merge(overrides)
  end

  @doc false
  # the audit row's changes: every head field or part that differs
  def changes(before, after_) do
    for k <- [:name, :slug, :status, :version | Definition.parts()],
        (a = before && Map.get(before, k)) != (b = Map.get(after_, k)),
        into: %{},
        do: {k, [a, b]}
  end

  @doc false
  def given(input, keys),
    do: input |> Map.take(keys) |> Map.reject(fn {_, v} -> is_nil(v) end)

  @doc false
  # a logo sent as `theme.logo_data` is stored and named by `theme.logo`
  def store_logo(%{theme: %{logo_data: data} = theme} = attrs) when is_binary(data) do
    with {:ok, %{"value" => file}} <- Ket.Icons.prepare(%{type: "image", data: data}) do
      theme = theme |> Map.delete(:logo_data) |> Map.put(:logo, "/api/v1/icons/" <> file)
      {:ok, %{attrs | theme: theme}}
    end
  end

  def store_logo(attrs), do: {:ok, attrs}

  @doc false
  def actor_id(actor), do: actor.key_id || actor.id
end

defmodule Ket.Ops.DsrForms.Item do
  @moduledoc "A data request form as the `dsr_forms.*` Ops return it (14 §14)."
  require OpenApiSpex
  alias Ket.Ops.DsrForms.Schemas
  OpenApiSpex.schema(Schemas.form())
end

defmodule Ket.Ops.DsrForms.List do
  @moduledoc "Op `dsr_forms.list` (14 §21)."
  alias Ket.DataRequests.Forms
  alias Ket.Ops.DsrForms.Schemas
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DsrFormsListInput",
      type: :object,
      properties: Map.put(Page.search_input("name or slug"), :env_id, Schemas.env_id()),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DsrFormsListOutput",
      type: :object,
      properties: %{forms: %Schema{type: :array, items: Schemas.summary()}, next: Page.next()},
      required: [:forms, :next]
    })
  end

  use Ket.Op,
    name: "dsr_forms.list",
    summary: "List data request forms",
    description: """
    The environment's data request forms by name: the public forms on which an app's end users ask for their data, its
    deletion or an opt-out (GDPR, CCPA). Each with its status (draft, published, closed), published version, public
    url and the submissions of the last 30 days by status. Read one with dsr_forms.get, its submissions with
    dsr_submissions.list. `limit` per page; pass `next` as `after`.
    """,
    permission: "compliance:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/dsr_forms"},
    risk: :read,
    toolset: :compliance,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env},
        output: %{
          forms: [
            Map.put(Schemas.summary_example(), :submissions, %{
              "accepted" => 4,
              "needs_review" => 1
            })
          ],
          next: nil
        },
        note: "the forms and what waits on them"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {rows, next}} <- Forms.list(opts[:target].env_id, Page.opts(input)) do
      {:ok,
       %{forms: for({f, n} <- rows, do: Map.put(Schemas.summary(f), :submissions, n)), next: next}}
    end
  end
end

defmodule Ket.Ops.DsrForms.Get do
  @moduledoc "Op `dsr_forms.get` (14 §21)."
  alias Ket.DataRequests.Forms
  alias Ket.Ops.DsrForms.{Item, Schemas}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(Schemas.ref_input("DsrFormsGetInput"))
  end

  use Ket.Op,
    name: "dsr_forms.get",
    summary: "Read a data request form",
    description: """
    One data request form by id or slug: the draft with every default filled in (request types, fields, verification,
    jurisdictions with deadlines, texts per locale, theme, abuse limits, routing), whether it differs from the
    published version, the texts each locale is missing, and problems: what stops it from being published.
    """,
    permission: "compliance:read",
    scope: :environment,
    input: Input,
    output: Item,
    http: {:get, "/api/v1/environments/:env_id/dsr_forms/:id"},
    risk: :read,
    toolset: :compliance,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env, id: "privacy"},
        output: Schemas.example(),
        note: "by slug"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, f} <- Forms.get(opts[:target].env_id, input.id), do: {:ok, Schemas.view(f)}
  end
end

defmodule Ket.Ops.DsrForms.Create do
  @moduledoc "Op `dsr_forms.create` (14 §21)."
  alias Ket.DataRequests.{Definition, Forms}
  alias Ket.Ops.DsrForms.{Item, Schemas}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DsrFormsCreateInput",
      type: :object,
      properties:
        Schemas.head() |> Map.merge(Schemas.parts()) |> Map.put(:env_id, Schemas.env_id()),
      required: [:env_id, :name, :slug],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "dsr_forms.create",
    summary: "Create a data request form",
    description: """
    Creates a draft form on which end users make privacy requests. Everything but name and slug has a default: all
    request types (access, erase, rectify, object, restrict, opt_out_sale, limit_sensitive; appeal and manual off), a
    required email field, an email link as the check of who asks, the location's jurisdiction with its legal deadline,
    English texts. Verified requests become data subject requests (dsr.list) by themselves, except erase and
    rectify, which wait for dsr_submissions.accept unless their auto_create is true. Nothing is public until
    dsr_forms.publish.
    """,
    permission: "compliance:write",
    scope: :environment,
    input: Input,
    output: Item,
    http: {:post, "/api/v1/environments/:env_id/dsr_forms"},
    risk: :write,
    toolset: :compliance,
    examples: [
      %{
        input: %{
          env_id: Schemas.ids().env,
          name: "Privacy requests",
          slug: "privacy",
          request_types: [%{type: "access"}, %{type: "erase"}, %{type: "opt_out_sale"}]
        },
        output: Schemas.example(%{status: "draft", version: 0, published_at: nil}),
        note: "three request types, defaults for the rest"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    attrs = Schemas.given(input, [:name, :slug | Definition.parts()])

    with {:ok, attrs} <- Schemas.store_logo(attrs),
         {:ok, f} <- Forms.create(opts[:target], attrs, Schemas.actor_id(actor)),
         do: {:ok, Schemas.view(f), Map.put(Schemas.changes(nil, f), :form_id, [nil, f.id])}
  end
end

defmodule Ket.Ops.DsrForms.Update do
  @moduledoc "Op `dsr_forms.update` (14 §21)."
  alias Ket.DataRequests.{Definition, Forms}
  alias Ket.Ops.DsrForms.{Item, Schemas}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.ref_input("DsrFormsUpdateInput", Map.merge(Schemas.head(), Schemas.parts()))
    )
  end

  use Ket.Op,
    name: "dsr_forms.update",
    summary: "Change a data request form",
    description: """
    Changes the draft of a data request form. Each part given (request_types, fields, verification, jurisdictions,
    content, locales, theme, protection, routing) replaces that part whole, with defaults for what it leaves out: read
    it with dsr_forms.get first. The public keeps the published version until dsr_forms.publish; a new slug changes the
    public address at once and breaks links to the old one.
    """,
    permission: "compliance:write",
    scope: :environment,
    input: Input,
    output: Item,
    http: {:patch, "/api/v1/environments/:env_id/dsr_forms/:id"},
    risk: :write,
    toolset: :compliance,
    examples: [
      %{
        input: %{
          env_id: Schemas.ids().env,
          id: "privacy",
          verification: %{email: "code", user_token: "optional"}
        },
        output: Schemas.example(%{unpublished_changes: true}),
        note: "check by a 6-digit code, or by the app's signed user token"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs = Schemas.given(input, [:name, :slug | Definition.parts()])

    with {:ok, old} <- Forms.get(opts[:target].env_id, input.id),
         {:ok, attrs} <- Schemas.store_logo(attrs),
         {:ok, f} <- Forms.update(old, attrs),
         do: {:ok, Schemas.view(f), Schemas.changes(old, f)}
  end
end

defmodule Ket.Ops.DsrForms.Delete do
  @moduledoc "Op `dsr_forms.delete` (14 §21)."
  alias Ket.DataRequests.Forms
  alias Ket.Ops.DsrForms.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(Schemas.ref_input("DsrFormsDeleteInput"))
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DsrFormsDeleteOutput",
      type: :object,
      properties: %{id: %Schema{type: :string}, deleted: %Schema{type: :boolean}}
    })
  end

  use Ket.Op,
    name: "dsr_forms.delete",
    summary: "Delete a data request form",
    description: """
    Deletes a data request form: its public address answers 404 and its slug is free again. Submissions stay, keep
    their deadlines and are still handled. To stop new requests but tell visitors where to write instead, use
    dsr_forms.close.
    """,
    permission: "compliance:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:delete, "/api/v1/environments/:env_id/dsr_forms/:id"},
    risk: :destructive,
    confirm: :destructive,
    toolset: :compliance,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env, id: Schemas.ids().form},
        output: %{id: Schemas.ids().form, deleted: true},
        note: "remove a form"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, f} <- Forms.get(opts[:target].env_id, input.id),
         {:ok, _} <- Forms.delete(f),
         do: {:ok, %{id: f.id, deleted: true}, %{form_id: [f.id, nil], slug: [f.slug, nil]}}
  end
end

defmodule Ket.Ops.DsrForms.Publish do
  @moduledoc "Op `dsr_forms.publish` (14 §15, §21)."
  alias Ket.DataRequests.Forms
  alias Ket.Ops.DsrForms.{Item, Schemas}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(Schemas.ref_input("DsrFormsPublishInput"))
  end

  use Ket.Op,
    name: "dsr_forms.publish",
    summary: "Publish a data request form",
    description: """
    Freezes the draft as the next version and serves it to the public; opens a closed form again. Refused
    (invalid_input, details.problems) without an enabled request type or an identity field, when a request type checks
    the email address and the environment can send no email (no_email_channel: add an email connection or set
    KET_SMTP_URL), when KET_PUBLIC_URL is not set, or when the captcha or notify integration does not exist.
    """,
    permission: "compliance:write",
    scope: :environment,
    input: Input,
    output: Item,
    http: {:post, "/api/v1/environments/:env_id/dsr_forms/:id/publish"},
    risk: :write,
    toolset: :compliance,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env, id: "privacy"},
        output: Schemas.example(),
        note: "serve the draft"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, old} <- Forms.get(opts[:target].env_id, input.id),
         {:ok, f} <- Forms.publish(old),
         do: {:ok, Schemas.view(f), Map.put(Schemas.changes(old, f), :form_id, [f.id, f.id])}
  end
end

defmodule Ket.Ops.DsrForms.Close do
  @moduledoc "Op `dsr_forms.close` (14 §21)."
  alias Ket.DataRequests.Forms
  alias Ket.Ops.DsrForms.{Item, Schemas}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(Schemas.ref_input("DsrFormsCloseInput"))
  end

  use Ket.Op,
    name: "dsr_forms.close",
    summary: "Close a data request form",
    description: """
    Stops new submissions: visitors get the form's closed_md text (say there how to reach you, since people keep their
    right to ask). Submissions there are go on and their status pages stay. dsr_forms.publish opens the form again.
    """,
    permission: "compliance:write",
    scope: :environment,
    input: Input,
    output: Item,
    http: {:post, "/api/v1/environments/:env_id/dsr_forms/:id/close"},
    risk: :write,
    toolset: :compliance,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env, id: "privacy"},
        output: Schemas.example(%{status: "closed"}),
        note: "take no new requests"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, old} <- Forms.get(opts[:target].env_id, input.id),
         {:ok, f} <- Forms.close(old),
         do: {:ok, Schemas.view(f), Map.put(Schemas.changes(old, f), :form_id, [f.id, f.id])}
  end
end

defmodule Ket.Ops.DsrForms.Duplicate do
  @moduledoc "Op `dsr_forms.duplicate` (14 §21)."
  alias Ket.DataRequests.Forms
  alias Ket.Ops.DsrForms.{Item, Schemas}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.ref_input("DsrFormsDuplicateInput", Schemas.head(), [:name, :slug])
    )
  end

  use Ket.Op,
    name: "dsr_forms.duplicate",
    summary: "Copy a data request form",
    description: """
    Copies the draft of a data request form into a new draft with its own name and slug. Submissions and the published
    version are not copied.
    """,
    permission: "compliance:write",
    scope: :environment,
    input: Input,
    output: Item,
    http: {:post, "/api/v1/environments/:env_id/dsr_forms/:id/duplicate"},
    risk: :write,
    toolset: :compliance,
    examples: [
      %{
        input: %{
          env_id: Schemas.ids().env,
          id: "privacy",
          name: "Privacy (EU)",
          slug: "privacy-eu"
        },
        output:
          Schemas.example(%{
            id: "dsf_01h455vb4pex5vsknk084sn02r",
            name: "Privacy (EU)",
            slug: "privacy-eu",
            status: "draft",
            version: 0,
            published_at: nil,
            url: "https://ket.example.com/p/v1/dsr/acme/shop/privacy-eu"
          }),
        note: "start a second form from the first"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, f} <- Forms.get(opts[:target].env_id, input.id),
         {:ok, copy} <- Forms.duplicate(f, input.slug, input.name, Schemas.actor_id(actor)),
         do:
           {:ok, Schemas.view(copy),
            %{form_id: [nil, copy.id], from: [nil, f.id], slug: [nil, copy.slug]}}
  end
end

defmodule Ket.Ops.DsrForms.Preview do
  @moduledoc "Op `dsr_forms.preview` (14 §15, §21)."
  alias Ket.DataRequests.{Definition, Forms}
  alias Ket.Ops.DsrForms.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.ref_input("DsrFormsPreviewInput", %{
        locale: %Schema{
          type: :string,
          maxLength: 35,
          description: "default: the form's first locale"
        },
        page: %Schema{
          type: :string,
          enum: ~w(form sent code verify status needs_info download closed),
          description: "the page html shows; default form"
        },
        scheme: %Schema{
          type: :string,
          enum: ~w(light dark),
          description: "default: the form's own, or the viewer's system"
        },
        draft: %Schema{
          type: :object,
          properties: Map.merge(Schemas.head(), Schemas.parts()),
          additionalProperties: false,
          description:
            "changes shown on top of the stored draft, as dsr_forms.update takes them; not saved"
        }
      })
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DsrFormsPreviewOutput",
      type: :object,
      properties: %{
        html: %Schema{
          type: :string,
          description:
            "the page as the public would see it, complete in itself (an iframe's srcdoc)"
        },
        definition: %Schema{
          type: :object,
          additionalProperties: true,
          description: "what the page and the widget would get of the draft"
        },
        emails: %Schema{
          type: :array,
          description: "every message to a requester, rendered with sample values",
          items: %Schema{
            type: :object,
            properties: %{
              kind: %Schema{type: :string},
              subject: %Schema{type: :string},
              text: %Schema{type: :string},
              template: %Schema{
                type: :object,
                description: "the Liquid it is rendered from: the form's own or the built-in one",
                properties: %{subject: %Schema{type: :string}, body: %Schema{type: :string}}
              }
            }
          }
        },
        missing: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "texts this locale leaves to a fallback"
        },
        problems: %Schema{type: :array, items: Schemas.problem()}
      }
    })
  end

  use Ket.Op,
    name: "dsr_forms.preview",
    summary: "Preview a data request form",
    description: """
    Shows the draft of a data request form in one locale without publishing it: the HTML of one of its pages with sample
    values, the definition the page and the widget would get, every email a requester can receive, the texts missing in
    that locale, and what stops the draft from being published. `draft` tries changes on top of the stored draft.
    Saves nothing and sends nothing.
    """,
    permission: "compliance:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/dsr_forms/:id/preview"},
    risk: :read,
    toolset: :compliance,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env, id: "privacy", locale: "en"},
        output: %{
          html: "<!doctype html><html lang=\"en\" dir=\"ltr\">…</html>",
          definition: %{"id" => Schemas.ids().form, "version" => 2, "locale" => "en"},
          emails: [
            %{
              kind: "received",
              subject: "We received your privacy request",
              text: "We received your request to Shop: Get a copy of my data.",
              template: %{
                subject: "We received your privacy request",
                body: "We received your request to {{ app }}: {{ request }}."
              }
            }
          ],
          missing: [],
          problems: []
        },
        note: "the English form"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    draft = Schemas.given(input.draft || %{}, [:name, :slug | Definition.parts()])

    with {:ok, f} <- Forms.get(opts[:target].env_id, input.id),
         {:ok, f} <- Forms.overlay(f, draft),
         do: {:ok, Forms.preview(f, Map.take(input, [:locale, :page, :scheme]))}
  end
end

defmodule Ket.Ops.DsrForms.EmbedCode do
  @moduledoc "Op `dsr_forms.embed_code` (14 §15 \"Get code\", §16.2)."
  alias Ket.DataRequests.{Assets, Forms}
  alias Ket.Ops.DsrForms.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(Schemas.ref_input("DsrFormsEmbedCodeInput"))
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DsrFormsEmbedCodeOutput",
      type: :object,
      properties: %{
        url: %Schema{type: :string, description: "the hosted page"},
        status: %Schema{type: :string, enum: ~w(draft published closed)},
        allowed_origins: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description:
            "the sites that may embed the form; without the site here only a link works"
        },
        snippets: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              kind: %Schema{type: :string, enum: ~w(script dialog pinned react js iframe link)},
              title: %Schema{type: :string},
              language: %Schema{type: :string},
              content: %Schema{type: :string}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "dsr_forms.embed_code",
    summary: "Get the code that puts a data request form on a site",
    description: """
    Copy-paste code for a data request form: script (the widget where the tag is), dialog (opened by your own
    link or button), pinned (the script with its integrity hash: replace it after every Ket update, the browser refuses the
    changed file), react and js (the npm package @ket/ui), iframe and link (the hosted page). All but link need the
    site's origin in protection.allowed_origins (dsr_forms.update, then dsr_forms.publish). The page works without
    JavaScript, so link to it from <noscript> or the privacy policy too.
    """,
    permission: "compliance:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/dsr_forms/:id/embed_code"},
    risk: :read,
    toolset: :compliance,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env, id: "privacy"},
        output: %{
          url: "https://ket.example.com/p/v1/dsr/acme/shop/privacy",
          status: "published",
          allowed_origins: ["https://shop.example"],
          snippets: [
            %{
              kind: "script",
              title: "Script",
              language: "html",
              content:
                ~s(<script src="https://ket.example.com/p/v1/dsr/widget.js" ) <>
                  ~s(data-form="https://ket.example.com/p/v1/dsr/acme/shop/privacy" async></script>)
            }
          ]
        },
        note: "the first of the snippets"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, f} <- Forms.get(opts[:target].env_id, input.id) do
      url = Forms.url(f)

      {:ok,
       %{
         url: url,
         status: f.status,
         allowed_origins: f.protection["allowed_origins"],
         snippets: Assets.snippets(url)
       }}
    end
  end
end
