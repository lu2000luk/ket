defmodule Ket.Ops.Surveys.FormSchemas do
  @moduledoc false
  # shared schemas of the form platform Ops (14 Part B)
  alias OpenApiSpex.Schema

  def mapping,
    do: %Schema{
      type: :array,
      maxItems: 200,
      description:
        "one entry per platform question: ref (the platform question id), type (nps, csat, ces, rating, " <>
          "single_choice, multi_choice, open_text, skip, respondent), id (the Ket question id, a-z0-9_), title, " <>
          "choices [{label, value}]; questions left out are skipped",
      items: %Schema{
        type: :object,
        properties: %{
          ref: %Schema{type: :string, maxLength: 200},
          type: %Schema{type: :string, maxLength: 20},
          id: %Schema{type: :string, maxLength: 32},
          title: %Schema{type: :string, maxLength: 500},
          choices: %Schema{
            type: :array,
            maxItems: 20,
            items: %Schema{
              type: :object,
              properties: %{
                label: %Schema{type: :string, maxLength: 200},
                value: %Schema{type: :string, maxLength: 64}
              }
            }
          }
        },
        required: [:ref]
      }
    }

  def respondent,
    do: %Schema{
      type: :object,
      description:
        "how responses link to users: param (the hidden field or URL parameter, default ket_respondent), kind " <>
          "(app_user_id, distinct_id or email) and signed (default true: the value is Ket's respondent token)",
      properties: %{
        param: %Schema{type: :string, maxLength: 64},
        kind: %Schema{type: :string, enum: ~w(app_user_id distinct_id email)},
        signed: %Schema{type: :boolean}
      },
      additionalProperties: false
    }

  def prefill_url,
    do: %Schema{
      type: :string,
      maxLength: 4096,
      nullable: true,
      description:
        "Google and Microsoft Forms: a pre-filled link with `ket-respondent` typed in the question that holds " <>
          "the token; empty clears it"
    }

  # reading a platform's forms needs integrations:read too (14 §12)
  def read_integrations(actor, target) do
    if Ket.Authz.can?(actor, "integrations:read", target),
      do: :ok,
      else: {:error, Ket.Error.new(:forbidden, "reading forms needs integrations:read")}
  end

  # nested input maps (atom keys) as the string-keyed maps the context takes
  def plain(nil), do: nil
  def plain(v), do: v |> Jason.encode!() |> Jason.decode!()
end

defmodule Ket.Ops.Forms.List do
  @moduledoc "Op `forms.list` (14 §10.1): the forms a `survey_source` integration reaches."
  alias Ket.Feedback.Imports
  alias Ket.Ops.Integrations.Schemas
  alias Ket.Ops.Surveys.FormSchemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FormsListInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        integration: Schemas.id()
      },
      required: [:project_id, :integration],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FormsListOutput",
      type: :object,
      properties: %{
        forms: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              id: %Schema{type: :string},
              title: %Schema{type: :string, nullable: true},
              url: %Schema{type: :string, nullable: true}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "forms.list",
    summary: "List the forms of a form platform integration",
    description: """
    Lists the forms (id, title, public URL) that a form platform integration (capability survey_source: Typeform,
    Google Forms, Tally, Jotform, SurveyMonkey, Formbricks, LimeSurvey, Fillout or a form webhook) reaches with its
    credentials, read live from the platform. Pick one for forms.preview_mapping and surveys.link_form. Needs
    integrations:read too.
    """,
    permission: "surveys:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/forms/:integration"},
    risk: :read,
    toolset: :feedback,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q", integration: "typeform"},
        output: %{
          forms: [
            %{id: "aBcD1234", title: "Product NPS", url: "https://acme.typeform.com/to/aBcD1234"}
          ]
        },
        note: "the forms of the typeform install"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with :ok <- FormSchemas.read_integrations(actor, opts[:target]),
         {:ok, forms} <- Imports.forms(opts[:target], input.integration),
         do: {:ok, %{forms: forms}}
  end
end

defmodule Ket.Ops.Forms.Preview do
  @moduledoc "Op `forms.preview_mapping` (14 §10.2): a form's definition with the proposed mapping."
  alias Ket.Feedback.Imports
  alias Ket.Ops.Integrations.Schemas
  alias Ket.Ops.Surveys.FormSchemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FormsPreviewMappingInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        integration: Schemas.id(),
        form_id: %Schema{type: :string, maxLength: 200}
      },
      required: [:project_id, :integration, :form_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FormsPreviewMappingOutput",
      type: :object,
      properties: %{
        form: %Schema{
          type: :object,
          additionalProperties: true,
          description:
            "id, title, url, questions [{ref, title, kind, suggest, low, high, choices}], hidden"
        },
        mapping: %Schema{type: :array, items: %Schema{type: :object, additionalProperties: true}},
        respondent: %Schema{type: :object, additionalProperties: true}
      }
    })
  end

  use Ket.Op,
    name: "forms.preview_mapping",
    summary: "Preview the mapping of a form",
    description: """
    Reads one form of a form platform integration and proposes how it maps to a Ket survey: NPS questions → nps,
    scales and ratings → rating (csat or ces when picked), choices → single_choice / multi_choice with values
    slugged from the labels, text → open_text, matrix, ranking, uploads and the like → skip (kept raw). The
    respondent proposal names the hidden field that links responses to users. Edit the mapping and pass it to
    surveys.link_form. Needs integrations:read too.
    """,
    permission: "surveys:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/forms/:integration/:form_id/mapping"},
    risk: :read,
    toolset: :feedback,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          integration: "typeform",
          form_id: "aBcD1234"
        },
        output: %{
          form: %{id: "aBcD1234", title: "Product NPS", hidden: ["ket_respondent"]},
          mapping: [
            %{ref: "q1", title: "How likely are you to recommend us?", type: "nps", id: "nps"}
          ],
          respondent: %{param: "ket_respondent", kind: "app_user_id", signed: true}
        },
        note: "propose a mapping"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with :ok <- FormSchemas.read_integrations(actor, opts[:target]),
         do: Imports.preview(opts[:target], input.integration, input.form_id)
  end
end

defmodule Ket.Ops.Surveys.LinkForm do
  @moduledoc "Op `surveys.link_form` (14 §10.1): a survey's questions and responses come from a form platform."
  alias Ket.Feedback.{Imports, Surveys}
  alias Ket.Ops.Integrations.Schemas
  alias Ket.Ops.Surveys.{FormSchemas, Item}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Surveys.FormSchemas

    OpenApiSpex.schema(%{
      title: "SurveysLinkFormInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        id: %Schema{type: :string, description: "`srv_` id or key"},
        integration: Schemas.id(),
        form_id: %Schema{type: :string, maxLength: 200},
        mapping: FormSchemas.mapping(),
        respondent: FormSchemas.respondent(),
        prefill_url: FormSchemas.prefill_url(),
        store_respondent_email: %Schema{
          type: :boolean,
          description: "keep the platform's respondent email"
        },
        backfill: %Schema{type: :boolean, description: "import past responses now (default true)"}
      },
      required: [:project_id, :id, :integration, :form_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "surveys.link_form",
    summary: "Link a survey to a platform form",
    description: """
    Links a survey to a form of a form platform integration: the survey's questions are replaced by the mapped
    ones (omit mapping for the proposal of forms.preview_mapping), Ket registers the platform's webhook or watch
    where it can, and past responses are imported in every environment where the survey is active or paused
    (backfill false skips that; backfilled responses fire no hooks). Responses land as feedback with source survey
    and metadata.import; a respondent token in the hidden field (surveys.link) links them to users. Respondent
    kind distinct_id or app_user_id with signed false trusts a raw id instead.
    """,
    permission: "surveys:write",
    scope: :project,
    input: Input,
    output: Item,
    http: {:put, "/api/v1/projects/:project_id/surveys/:id/form"},
    risk: :write,
    toolset: :feedback,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          id: "nps-q4",
          integration: "typeform",
          form_id: "aBcD1234"
        },
        output: Item.example(),
        note: "link with the proposed mapping"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with :ok <- FormSchemas.read_integrations(actor, opts[:target]) do
      attrs = %{
        integration: input.integration,
        form_id: input.form_id,
        mapping: FormSchemas.plain(input.mapping),
        respondent: FormSchemas.plain(input.respondent),
        prefill_url: input.prefill_url,
        store_respondent_email: input.store_respondent_email,
        backfill: input.backfill
      }

      with {:ok, s, changes} <-
             Imports.link(opts[:target], input.id, attrs, Schemas.created_by(actor)),
           do: {:ok, Surveys.render(s), changes}
    end
  end
end

defmodule Ket.Ops.Surveys.UpdateMapping do
  @moduledoc "Op `surveys.update_mapping` (14 §10.2)."
  alias Ket.Feedback.{Imports, Surveys}
  alias Ket.Ops.Surveys.{FormSchemas, Item}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Surveys.FormSchemas

    OpenApiSpex.schema(%{
      title: "SurveysUpdateMappingInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        id: %Schema{type: :string, description: "`srv_` id or key"},
        mapping: FormSchemas.mapping(),
        respondent: FormSchemas.respondent(),
        prefill_url: FormSchemas.prefill_url(),
        store_respondent_email: %Schema{type: :boolean}
      },
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "surveys.update_mapping",
    summary: "Change a linked survey's mapping",
    description: """
    Changes how a linked survey maps its platform form (mapping, respondent, prefill_url,
    store_respondent_email; omitted fields are kept) against the form's current definition, and confirms it:
    questions the platform added (pending) or changed (changed, not imported until confirmed) are cleared. The
    survey's questions are rebuilt; past responses keep their answers.
    """,
    permission: "surveys:write",
    scope: :project,
    input: Input,
    output: Item,
    http: {:patch, "/api/v1/projects/:project_id/surveys/:id/form"},
    risk: :write,
    toolset: :feedback,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          id: "nps-q4",
          mapping: [%{ref: "q2", type: "csat", id: "csat"}]
        },
        output: Item.example(),
        note: "read a 5-point scale as CSAT"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs =
      %{
        mapping: FormSchemas.plain(input.mapping),
        respondent: FormSchemas.plain(input.respondent),
        prefill_url: input.prefill_url,
        store_respondent_email: input.store_respondent_email
      }
      |> Map.reject(fn {_k, v} -> is_nil(v) end)
      |> Map.merge(Ket.Op.nulls(opts, [:prefill_url]) |> Map.new(fn {k, nil} -> {k, ""} end))

    with {:ok, s, changes} <- Imports.update_mapping(opts[:target], input.id, attrs),
         do: {:ok, Surveys.render(s), changes}
  end
end

defmodule Ket.Ops.Surveys.UnlinkForm do
  @moduledoc "Op `surveys.unlink_form` (14 §10.1)."
  alias Ket.Feedback.{Imports, Surveys}
  alias Ket.Ops.Surveys.{Item, Ref}

  use Ket.Op,
    name: "surveys.unlink_form",
    summary: "Unlink a survey from its platform form",
    description: """
    Unlinks a survey from its form platform form: no more imports, the survey becomes native (served by the
    widget when active) and keeps its questions and every imported response. The platform webhook Ket registered
    stays on the platform; pushes to it are ignored.
    """,
    permission: "surveys:write",
    scope: :project,
    input: Ref,
    output: Item,
    http: {:delete, "/api/v1/projects/:project_id/surveys/:id/form"},
    risk: :write,
    toolset: :feedback,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q", id: "nps-q4"},
        output: Item.example(),
        note: "back to a native survey"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, s, changes} <- Imports.unlink(opts[:target], input.id),
         do: {:ok, Surveys.render(s), changes}
  end
end

defmodule Ket.Ops.Surveys.ImportNow do
  @moduledoc "Op `surveys.import_now` (14 §10.3)."
  alias Ket.Feedback.Imports
  alias Ket.Ops.Integrations.{RunView, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SurveysImportNowInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        survey_id: %Schema{type: :string, description: "`srv_` id or key"},
        backfill: %Schema{
          type: :boolean,
          description:
            "re-read every response from the start (no hooks fire); default false: what is new"
        }
      },
      required: [:env_id, :survey_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "surveys.import_now",
    summary: "Import a linked survey's responses now",
    description: """
    Starts an import run of a survey linked to a form platform in one environment: what is new since its cursor,
    or every response with backfill true (responses already imported collapse onto their rows; edited ones are
    updated). Returns the running isr_ run; follow it with surveys.import_runs. One import run per integration at
    a time (conflict otherwise).
    """,
    permission: "surveys:write",
    scope: :environment,
    input: Input,
    output: RunView,
    http: {:post, "/api/v1/environments/:env_id/surveys/:survey_id/import"},
    risk: :write,
    toolset: :feedback,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", survey_id: "nps-q4"},
        output: Schemas.run_example(%{status: "running", stats: %{}, finished_at: nil}),
        note: "pull what is new"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    kind = if input.backfill, do: :backfill, else: :sync

    with {:ok, run} <-
           Imports.import_now(opts[:target], input.survey_id, kind, Schemas.created_by(actor)),
         do: {:ok, Schemas.run(run), %{run: [nil, run.id]}}
  end
end

defmodule Ket.Ops.Surveys.ImportRuns do
  @moduledoc "Op `surveys.import_runs` (14 §10.3)."
  alias Ket.Feedback.Imports
  alias Ket.Ops.Integrations.{RunView, Schemas}
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SurveysImportRunsInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
          id: %Schema{type: :string, description: "`srv_` id or key"},
          env_id: %Schema{type: :string, description: "only the runs of this environment"}
        }),
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SurveysImportRunsOutput",
      type: :object,
      properties: %{runs: %Schema{type: :array, items: RunView}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "surveys.import_runs",
    summary: "List a linked survey's import runs",
    description: """
    Lists the import runs (isr_, newest first) of a survey linked to a form platform: sync and backfill runs of its
    integration that covered the survey, with status and stats (imported, duplicates, updated, skipped, failed).
    Paged with limit/after over the integration's runs, so a page may hold fewer rows than limit. The survey's
    external.last_error and external.push hold the latest problem.
    """,
    permission: "surveys:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/surveys/:id/import_runs"},
    risk: :read,
    toolset: :feedback,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q", id: "nps-q4", limit: 20},
        output: %{runs: [Schemas.run_example()], next: nil},
        note: "recent imports"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    target = Map.put(opts[:target], :env_id, input.env_id)

    with {:ok, {rows, next}} <- Imports.runs(target, input.id, Page.opts(input)),
         do: {:ok, %{runs: Enum.map(rows, &Schemas.run/1), next: next}}
  end
end

defmodule Ket.Ops.Surveys.Link do
  @moduledoc "Op `surveys.link` (14 §10.4): a user's own link to a linked survey's platform form."
  alias Ket.Feedback.Imports
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SurveysLinkInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        survey_id: %Schema{type: :string, description: "`srv_` id or key"},
        app_user_id: %Schema{type: :string, maxLength: 200, description: "the user's appId"},
        anonymous_id: %Schema{
          type: :string,
          maxLength: 200,
          description: "else their anonymousId"
        },
        params: %Schema{
          type: :object,
          additionalProperties: %Schema{type: :string, maxLength: 500},
          description: "more URL parameters (hidden fields such as plan or source)"
        }
      },
      required: [:env_id, :survey_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SurveysLinkOutput",
      type: :object,
      properties: %{url: %Schema{type: :string}}
    })
  end

  use Ket.Op,
    name: "surveys.link",
    summary: "A user's link to a linked survey's form",
    description: """
    Builds one user's link to the platform form of a linked survey (surveys.link_form): the form URL (or the
    pre-filled link) with the respondent hidden field set to a respondent token, ket_rt_…, the user id encrypted
    and bound to the environment and survey (not editable into another user, the id is not readable). The
    response it brings back is linked to that user and fires feedback.surveyResponse. For emails, messages,
    journeys and scripts (ket.utils.surveys.link); the SDK gets the same link from evaluate. Give app_user_id or
    anonymous_id.
    """,
    permission: "surveys:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/surveys/:survey_id/link"},
    risk: :read,
    toolset: :feedback,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          survey_id: "nps-q4",
          app_user_id: "user_42"
        },
        output: %{url: "https://acme.typeform.com/to/aBcD1234#ket_respondent=ket_rt_SFMyNTY..."},
        note: "a link for an email"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    who = %{app_user_id: input.app_user_id, anonymous_id: input.anonymous_id}

    with {:ok, url} <- Imports.link_url(opts[:target], input.survey_id, who, input.params || %{}),
         do: {:ok, %{url: url}}
  end
end
