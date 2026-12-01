defmodule Ket.Ops.AI.Providers.List do
  @moduledoc "Op `ai_providers.list` (04 §4.1, §18.1)."
  alias Ket.AI.Providers
  alias Ket.Ops.AI.{Provider, Schemas}
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiProvidersListInput",
      type: :object,
      properties:
        Map.merge(Schemas.scope_properties(), Page.search_input("slug, name or base URL")),
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiProvidersListOutput",
      type: :object,
      properties: %{
        providers: %Schema{type: :array, items: Provider},
        next: Page.next(),
        total: Page.total()
      }
    })
  end

  use Ket.Op,
    name: "ai_providers.list",
    summary: "List AI providers",
    description: """
    Lists AI providers (baseUrl, apiType, headers, settings, key fingerprints; never the key). Org scope (org_id
    only): the org-level providers. Project scope (project_id, optionally env_id): the effective set, the project's
    own providers (those serving env_id when given) plus the inherited org providers, each with owner, overridden_by
    (a project provider with the same slug wins) and disabled_in (envs the project turned it off in, null = all).
    Paged by slug, `limit` (default 50) and `after`; `q` searches slug, name and base URL, `total` counts the matches.
    """,
    permission: "ai:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/ai/providers"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org_id, project_id: Schemas.ids().project_id},
        output: %{providers: [Schemas.example()], next: nil, total: 1},
        note: "the providers a project can use"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    entries =
      for %{row: r} = e <- Providers.list(opts[:target]),
          Ket.Repo.Page.matches?(input.q, [r.slug, r.name, r.base_url]),
          do: e

    with {:ok, {page, next}} <-
           Ket.Repo.Page.list(entries, &Providers.sort_key/1, input.limit, input.after) do
      keys = Providers.keys(page)
      {:ok, %{providers: Enum.map(page, &Schemas.view(&1, keys)), next: next}}
    end
  end
end

defmodule Ket.Ops.AI.Providers.Get do
  @moduledoc "Op `ai_providers.get` (04 §4.1, §11)."
  alias Ket.AI.Providers
  alias Ket.Ops.AI.{Provider, Schemas}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiProvidersGetInput",
      type: :object,
      properties: Map.put(Schemas.scope_properties(), :id, Schemas.id()),
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_providers.get",
    summary: "Get an AI provider",
    description: """
    Reads one provider: org scope sees org providers, project scope its own and the org's (with overridden_by and
    disabled_in). The apiKey is write-only: has_key and the key secret's per-environment version and fingerprint
    are shown, never the value.
    """,
    permission: "ai:read",
    scope: :org,
    input: Input,
    output: Provider,
    http: {:get, "/api/v1/orgs/:org_id/ai/providers/:id"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: Map.take(Schemas.ids(), [:org_id, :project_id, :id]),
        output: Schemas.example(),
        note: "one provider"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, e} <- Providers.get(opts[:target], input.id), do: {:ok, Schemas.view(e)}
  end
end

defmodule Ket.Ops.AI.Providers.Create do
  @moduledoc "Op `ai_providers.create` (04 §4.1, §11, §18.1)."
  alias Ket.AI.Providers
  alias Ket.Ops.AI.{Provider, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiProvidersCreateInput",
      type: :object,
      properties:
        Schemas.scope_properties()
        |> Map.merge(Schemas.key_input())
        |> Map.merge(%{
          slug: %Schema{
            type: :string,
            maxLength: 32,
            description:
              "`[a-z0-9][a-z0-9_-]{0,31}`, unique per owner; direct model names are `<slug>/<model>`"
          },
          name: %Schema{
            type: :string,
            maxLength: 200,
            description: "display name (default: preset name or slug)"
          },
          preset: %Schema{
            type: :string,
            description:
              "a preset id (ai_providers.presets) that prefills base_url, api_type, headers, auth, settings"
          },
          base_url: %Schema{
            type: :string,
            maxLength: 2048,
            description: "upstream root, e.g. https://api.openai.com/v1"
          },
          api_type: Schemas.api_type(),
          script_id: %Schema{
            type: :string,
            description: "custom only: the project's js conversion script (`scr_` or slug)"
          },
          headers: Schemas.headers(),
          auth: %Schema{
            type: :string,
            enum: ["default", "none"],
            description:
              "none drops the apiType's default auth header (when headers carry their own)"
          },
          settings: Schemas.settings()
        }),
      required: [:org_id, :slug],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_providers.create",
    summary: "Create an AI provider",
    description: """
    Creates a provider (R-8: data, not a vendor list). Org scope (org_id only; needs ai:admin granted at org
    scope): usable by every project, never custom, one key for all. Project scope (project_id): the project's own,
    for every environment or only env_id; a project provider with an org provider's slug overrides it. apiType is
    openrouter, anthropic, google, openai (any OpenAI-compatible server) or custom (needs script_id). The key is
    write-only and stored as a secret `ai_provider_<slug>_key` (per environment for projects): api_key, api_keys
    per env, or api_key_secret to reuse a project secret; keyless local servers need none. preset prefills fields.
    A model cannot pass keys.
    """,
    permission: "ai:admin",
    scope: :org,
    input: Input,
    output: Provider,
    http: {:post, "/api/v1/orgs/:org_id/ai/providers"},
    risk: :write,
    toolset: :ai,
    confirm: :production,
    undo: {:inverse, "ai_providers.delete"},
    sensitive_inputs: [:api_key, :api_keys],
    examples: [
      %{
        input: %{
          org_id: Schemas.ids().org_id,
          project_id: Schemas.ids().project_id,
          slug: "openrouter",
          preset: "openrouter"
        },
        output: Schemas.example(%{has_key: false, key: nil}),
        note: "a project provider from a preset; the key is entered by a human"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    attrs = Schemas.attrs(input)

    with :ok <- Schemas.secret_ref_allowed(actor, attrs, opts[:target]),
         {:ok, e} <- Providers.create(opts[:target], attrs, Schemas.created_by(actor)) do
      view = Schemas.view(e)

      {:ok, view,
       Map.new(
         [:slug, :base_url, :api_type, :project_id, :env_id, :has_key],
         &{&1, [nil, Map.get(view, &1)]}
       )}
    end
  end
end

defmodule Ket.Ops.AI.Providers.Update do
  @moduledoc "Op `ai_providers.update` (04 §4.1, §11, §18.1)."
  alias Ket.AI.Providers
  alias Ket.Ops.AI.{Provider, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiProvidersUpdateInput",
      type: :object,
      properties:
        Schemas.scope_properties()
        |> Map.merge(Schemas.key_input())
        |> Map.merge(%{
          id: Schemas.id(),
          name: %Schema{type: :string, maxLength: 200},
          base_url: %Schema{type: :string, maxLength: 2048},
          api_type: Schemas.api_type(),
          script_id: %Schema{type: :string},
          headers: Schemas.headers(),
          auth: %Schema{type: :string, enum: ["default", "none"]},
          settings: Schemas.settings(),
          disabled: %Schema{
            type: :boolean,
            description:
              "turn the provider off; for an org provider under a project scope: for this project (or env_id)"
          },
          remove_key: %Schema{
            type: :boolean,
            description:
              "make the provider keyless (erases the key secret Ket created; a reused one is kept)"
          }
        }),
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_providers.update",
    summary: "Update an AI provider",
    description: """
    Changes a provider of the scope's owner: name, base_url, api_type, script_id, headers, auth, settings,
    disabled, and the key (api_key rotates the value in every environment the provider serves, or only env_id;
    api_keys; api_key_secret; remove_key). Rotation keeps the old key value readable for 24 h for in-flight calls.
    Under a project scope an org provider only takes disabled (writes a project or env disable; the org row is never
    edited); override it by creating a project provider with its slug. Org providers need ai:admin at org scope. A
    model cannot pass keys.
    """,
    permission: "ai:admin",
    scope: :org,
    input: Input,
    output: Provider,
    http: {:patch, "/api/v1/orgs/:org_id/ai/providers/:id"},
    risk: :write,
    toolset: :ai,
    confirm: :production,
    undo: :none,
    sensitive_inputs: [:api_key, :api_keys],
    examples: [
      %{
        input: Map.merge(Map.take(Schemas.ids(), [:org_id, :project_id, :id]), %{disabled: true}),
        output: Schemas.example(%{disabled: true}),
        note: "turn a provider off"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    attrs = Schemas.attrs(input)

    with :ok <- Schemas.secret_ref_allowed(actor, attrs, opts[:target]),
         {:ok, e, changes} <-
           Providers.update(opts[:target], input.id, attrs, Schemas.created_by(actor)),
         do: {:ok, Schemas.view(e), changes}
  end
end

defmodule Ket.Ops.AI.Providers.Delete do
  @moduledoc "Op `ai_providers.delete` (04 §4.1, §18.1)."
  alias Ket.AI.Providers
  alias Ket.Ops.AI.{Provider, Schemas}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiProvidersDeleteInput",
      type: :object,
      properties: Map.put(Schemas.scope_properties(), :id, Schemas.id()),
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_providers.delete",
    summary: "Delete an AI provider",
    description: """
    Deletes a provider of the scope's owner (an org provider only at org scope; a project disables it instead).
    Its direct-model toggles and project disables go with it, and the key secret Ket created for it is erased unless
    another provider uses it. `<slug>/<model>` names stop resolving to it at once (an org provider of the same slug
    takes over for projects that override it). Cannot be undone.
    """,
    permission: "ai:admin",
    scope: :org,
    input: Input,
    output: Provider,
    http: {:delete, "/api/v1/orgs/:org_id/ai/providers/:id"},
    risk: :destructive,
    toolset: :ai,
    confirm: :destructive,
    undo: :irreversible,
    examples: [
      %{
        input: Map.take(Schemas.ids(), [:org_id, :project_id, :id]),
        output: Schemas.example(),
        note: "retire a provider"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, e} <- Providers.delete(opts[:target], input.id) do
      view = Schemas.view(e, %{})
      {:ok, view, %{slug: [view.slug, nil]}}
    end
  end
end

defmodule Ket.Ops.AI.Providers.Test do
  @moduledoc "Op `ai_providers.test` (04 §11): the test button."
  alias Ket.AI.Providers
  alias Ket.Ops.AI.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiProvidersTestInput",
      type: :object,
      properties:
        Schemas.scope_properties()
        |> Map.put(:id, Schemas.id())
        |> Map.put(:timeout_ms, %Schema{type: :integer, minimum: 100, maximum: 30_000}),
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiProvidersTestOutput",
      type: :object,
      properties: %{
        ok: %Schema{type: :boolean},
        status: %Schema{type: :integer, nullable: true, description: "the upstream HTTP status"},
        latency_ms: %Schema{type: :integer},
        error: %Schema{
          type: :string,
          nullable: true,
          description:
            "provider_auth_failed, upstream_status, upstream_timeout, unreachable, nxdomain, invalid_header, blocked:<reason>, no_key"
        }
      }
    })
  end

  use Ket.Op,
    name: "ai_providers.test",
    summary: "Test an AI provider",
    description: """
    Makes one cheap authenticated call to the provider (openai: GET /models; openrouter: GET /key; anthropic: GET
    /v1/models; google: GET /v1beta/models; custom or settings.probe_path: that path) with its key and headers, and
    returns ok, the HTTP status and latency only, never a body. A project provider's key is per environment: pass
    env_id. A failed test is still a successful call with ok false (401/403 = provider_auth_failed).
    """,
    permission: "ai:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/ai/providers/:id/test"},
    # :read so the network call runs outside a write transaction; models still need an approval.
    # Audited: the call sends the key off-box.
    risk: :read,
    audit_read: true,
    confirm: :always,
    toolset: :ai,
    examples: [
      %{
        input: Schemas.ids(),
        output: %{ok: true, status: 200, latency_ms: 84, error: nil},
        note: "check the production key"
      }
    ]

  @impl true
  def run(_actor, input, opts),
    do: Providers.test(opts[:target], input.id, input.timeout_ms || 5_000)
end

defmodule Ket.Ops.AI.Providers.Presets do
  @moduledoc "Op `ai_providers.presets` (04 §4.1): the shipped presets."
  alias Ket.AI.Providers
  alias Ket.Ops.AI.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiProvidersPresetsInput",
      type: :object,
      properties: Schemas.scope_properties(),
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiProvidersPresetsOutput",
      type: :object,
      properties: %{
        presets: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              id: %Schema{type: :string},
              name: %Schema{type: :string},
              api_type: Schemas.api_type(),
              base_url: %Schema{type: :string, description: "<placeholders> must be replaced"},
              headers: Schemas.headers(),
              auth: %Schema{type: :string, enum: ["default", "none"]},
              settings: Schemas.settings(),
              keyless: %Schema{type: :boolean},
              template: %Schema{
                type: :string,
                description:
                  "custom presets: the script template (ai_providers.templates) to deploy first"
              },
              note: %Schema{type: :string}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "ai_providers.presets",
    summary: "List AI provider presets",
    description: """
    The shipped provider presets (OpenRouter, OpenAI, Anthropic, Google, Groq, Together, DeepSeek, xAI, Mistral,
    Fireworks, vLLM, Ollama, LM Studio, Azure OpenAI, Bedrock Mantle and Bedrock Runtime with an API key, plus the
    custom Vertex AI and Bedrock SigV4 ones): base_url, api_type, headers, auth and settings that
    ai_providers.create's `preset` prefills. A preset is never referenced after the provider exists. A base_url with
    a <placeholder> (host, resource, region, project) must be replaced. A custom preset names its `template`
    (ai_providers.templates): deploy that script first and pass its script_id.
    """,
    permission: "ai:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/ai/provider-presets"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org_id},
        output: %{
          presets: [
            %{
              id: "groq",
              name: "Groq",
              api_type: "openai",
              base_url: "https://api.groq.com/openai/v1"
            }
          ]
        },
        note: "what the provider form can prefill"
      }
    ]

  @impl true
  def run(_actor, _input, _opts), do: {:ok, %{presets: Providers.presets()}}
end

defmodule Ket.Ops.AI.Providers.Templates do
  @moduledoc "Op `ai_providers.templates` (04 §4.4, #84): the shipped custom-provider script templates."
  alias Ket.AI.Templates
  alias Ket.Ops.AI.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiProvidersTemplatesInput",
      type: :object,
      properties: Schemas.scope_properties(),
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiProvidersTemplatesOutput",
      type: :object,
      properties: %{
        templates: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              id: %Schema{type: :string},
              name: %Schema{type: :string},
              preset: %Schema{
                type: :string,
                description: "the ai_providers.create preset to use with it"
              },
              base_url: %Schema{type: :string, description: "<placeholders> must be replaced"},
              settings: Schemas.settings(),
              note: %Schema{type: :string},
              slug: %Schema{
                type: :string,
                description:
                  "the provider slug the script registers (its SLUG constant; rename both together)"
              },
              secrets: %Schema{
                type: :array,
                items: %Schema{type: :string},
                description: "project secrets the script reads"
              },
              source: %Schema{
                type: :string,
                description: "the TypeScript source to deploy as a js script"
              },
              fixtures: %Schema{
                type: :array,
                items: %Schema{type: :object, additionalProperties: true},
                description:
                  "{name, input, expect}: ai_providers.simulate_convert inputs and what they produce"
              }
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "ai_providers.templates",
    summary: "List custom AI provider script templates",
    description: """
    The shipped conversion-script templates for custom providers: Vertex AI (Gemini, Anthropic and OpenAI chat
    clients; a service-account key signs a self-signed JWT) and Amazon Bedrock Runtime with IAM credentials (AWS
    SigV4; Anthropic Messages through InvokeModel with the binary event stream decoded, OpenAI chat and Responses).
    Each has its TypeScript source, the provider slug it registers, the project secrets it reads, the preset to
    create the provider with, and simulate_convert fixtures (input plus the expected output) to test the deployed
    script. Flow: create a js script from `source`, deploy it, then ai_providers.create with `preset` and
    `script_id`, then ai_providers.simulate_convert with a fixture's input.
    """,
    permission: "ai:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/ai/provider-templates"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org_id},
        output: %{
          templates: [
            %{
              id: "vertex-ai",
              name: "Google Vertex AI (service account)",
              preset: "vertex-ai",
              slug: "vertex",
              secrets: ["VERTEX_SERVICE_ACCOUNT"],
              source: "const SLUG = \"vertex\"; …",
              fixtures: []
            }
          ]
        },
        note: "what the provider form offers for custom providers"
      }
    ]

  @impl true
  def run(_actor, _input, _opts), do: {:ok, %{templates: Templates.all()}}
end

defmodule Ket.Ops.AI.Providers.Resolve do
  @moduledoc "Op `ai_providers.resolve` (04 §2.2): how a direct model name resolves in an environment."
  alias Ket.AI.AbortPolicy
  alias Ket.AI.Providers
  alias Ket.Ops.AI.AbortBehavior
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiProvidersResolveInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        model: %Schema{
          type: :string,
          maxLength: 300,
          description: "`<provider slug>/<upstream model>`"
        }
      },
      required: [:env_id, :model],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiProvidersResolveOutput",
      type: :object,
      properties: %{
        provider_id: %Schema{type: :string},
        owner: %Schema{type: :string, enum: ["org", "project"]},
        slug: %Schema{type: :string},
        api_type: %Schema{
          type: :string,
          enum: ["openrouter", "anthropic", "google", "openai", "custom"]
        },
        base_url: %Schema{type: :string},
        upstream_model: %Schema{type: :string},
        on_client_abort: AbortBehavior.schema(),
        key_fingerprint: %Schema{type: :string, nullable: true}
      }
    })
  end

  use Ket.Op,
    name: "ai_providers.resolve",
    summary: "Resolve a direct AI model name",
    description: """
    Resolves `<slug>/<upstream_model>` the way the proxy does in this environment: the provider with that slug in
    the effective set (project provider first, then org; org providers the project disabled are absent), then the
    model's direct access: its explicit choice (ai_direct_models.set), else the default for catalog models
    (ai_direct_models.get_default). Errors: unknown_model (404), model_not_allowed (403, access off),
    no_healthy_target (503, provider disabled or without a key value here).
    """,
    permission: "ai:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/ai/resolve"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          model: "openrouter/deepseek/deepseek-v3.2"
        },
        output: %{
          provider_id: "prv_01h455vb4pex5vsknk084sn02q",
          owner: "org",
          slug: "openrouter",
          api_type: "openrouter",
          base_url: "https://openrouter.ai/api/v1",
          upstream_model: "deepseek/deepseek-v3.2",
          on_client_abort: "cancel",
          key_fingerprint: "9f86d081"
        },
        note: "an org provider's model with direct access on"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, %{provider: p} = r} <-
           Providers.resolve_model(opts[:target].env_id, input.model) do
      {:ok,
       %{
         provider_id: p.id,
         owner: p.owner,
         slug: p.slug,
         api_type: p.api_type,
         base_url: p.base_url,
         upstream_model: r.upstream_model,
         on_client_abort: AbortPolicy.view(r.on_client_abort),
         key_fingerprint: p.key_fingerprint
       }}
    end
  end
end

defmodule Ket.Ops.AI.Providers.SimulateConvert do
  @moduledoc "Op `ai_providers.simulate_convert` (04 §4.4): the custom provider's dry run."
  alias Ket.AI.Adapter.Custom
  alias Ket.Ops.AI.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiProvidersSimulateConvertInput",
      type: :object,
      properties:
        Schemas.scope_properties()
        |> Map.merge(%{
          id: Schemas.id(),
          client_format: %Schema{
            type: :string,
            enum: ["openai.chat", "openai.responses", "anthropic.messages", "gemini.generate"],
            description: "the format of body (default openai.chat)"
          },
          body: %Schema{
            type: :object,
            additionalProperties: true,
            description: "a sample client request"
          },
          model: %Schema{
            type: :string,
            description: "upstream model (default: body.model without `<slug>/`)"
          },
          stream: %Schema{type: :boolean},
          headers: %Schema{type: :object, additionalProperties: %Schema{type: :string}},
          upstream: %Schema{
            type: :object,
            additionalProperties: false,
            properties: %{
              status: %Schema{type: :integer, minimum: 100, maximum: 599},
              headers: %Schema{type: :object, additionalProperties: %Schema{type: :string}},
              body: %Schema{description: "JSON value or text"}
            },
            description:
              "a sample upstream response: convertResponse, or convertError when status >= 400"
          },
          upstream_events: %Schema{
            type: :array,
            maxItems: 64,
            items: %Schema{
              type: :object,
              properties: %{
                event: %Schema{type: :string},
                data: %Schema{type: :string},
                base64: %Schema{type: :string}
              }
            },
            description: "a sample batch of upstream stream events for convertStream"
          },
          state: %Schema{description: "convertStream state of the previous batch"},
          final: %Schema{type: :boolean, description: "convertStream final flag (default true)"},
          version_id: %Schema{
            type: :string,
            description: "a version deployed in env_id (default: the live one)"
          },
          mocks: %Schema{
            type: :object,
            additionalProperties: true,
            description: "bridge op answers (scripts.test)"
          },
          deadline_ms: %Schema{type: :integer, minimum: 1, maximum: 30_000}
        }),
      required: [:org_id, :env_id, :id, :body],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiProvidersSimulateConvertOutput",
      type: :object,
      properties: %{
        request: %Schema{
          type: :object,
          nullable: true,
          additionalProperties: true,
          description:
            "the upstream request convertRequest produced: method, url, headers ({{apiKey}} kept), body"
        },
        response: %Schema{
          type: :object,
          nullable: true,
          additionalProperties: true,
          description:
            "the client response convertResponse produced: status, headers, body, usage"
        },
        verdict: %Schema{
          type: :object,
          nullable: true,
          additionalProperties: true,
          description:
            "the error verdict (convertError or the default): action, code, status, message"
        },
        stream: %Schema{
          type: :object,
          nullable: true,
          additionalProperties: true,
          description: "convertStream's emit, the framed client bytes, state and usage"
        },
        steps: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              hook: %Schema{type: :string, nullable: true},
              status: %Schema{type: :string},
              error: %Schema{type: :string, nullable: true},
              logs: %Schema{
                type: :array,
                items: %Schema{type: :object, additionalProperties: true}
              },
              wall_us: %Schema{type: :integer}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "ai_providers.simulate_convert",
    summary: "Dry-run a custom provider's conversion script",
    description: """
    Runs a custom provider's conversion hooks on sample bodies in env_id, on the sandbox pool with a mocked bridge
    (like scripts.test), without calling the provider: convertRequest on body (in client_format), then
    convertResponse on upstream (or convertError when its status is >= 400) and convertStream on upstream_events.
    Returns the produced upstream request ({{apiKey}} placeholders kept, the key is never shown), the client
    response with usage, the error verdict, the framed stream, and per-hook status, error and logs. The dashboard
    Providers page uses it as the script's test button.
    """,
    permission: "ai:write",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/ai/providers/:id/simulate_convert"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input:
          Map.merge(Schemas.ids(), %{
            body: %{model: "mine/llm-1", messages: [%{role: "user", content: "hi"}]},
            upstream: %{status: 200, body: %{text: "hello", tokens: %{in: 3, out: 1}}}
          }),
        output: %{
          request: %{
            method: "POST",
            url: "https://llm.lan/generate",
            headers: %{
              "authorization" => "Bearer {{apiKey}}",
              "content-type" => "application/json"
            },
            body: %{model: "llm-1", prompt: "hi"}
          },
          response: %{
            status: 200,
            headers: %{"content-type" => "application/json"},
            body: %{choices: [%{message: %{role: "assistant", content: "hello"}}]},
            usage: %{input: 3, output: 1}
          },
          verdict: nil,
          stream: nil,
          steps: [
            %{
              hook: "ai.provider.convertRequest:mine",
              status: "ok",
              error: nil,
              logs: [],
              wall_us: 900
            },
            %{
              hook: "ai.provider.convertResponse:mine",
              status: "ok",
              error: nil,
              logs: [],
              wall_us: 700
            }
          ]
        },
        note: "test a conversion script before routing traffic to it"
      }
    ]

  @impl true
  def run(_actor, input, opts),
    do:
      Custom.simulate(
        opts[:target],
        input.id,
        input |> Map.from_struct() |> Map.reject(fn {_, v} -> v == nil end) |> Map.delete(:id)
      )
end

defmodule Ket.Ops.AI.Providers.UndoCorrection do
  @moduledoc "Op `ai_providers.undo_correction` (04 §5.3, as built Milestone F)."
  alias Ket.AI.{ParamCorrections, Providers}
  alias Ket.Ops.AI.{Provider, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiProvidersUndoCorrectionInput",
      type: :object,
      properties:
        Schemas.scope_properties()
        |> Map.merge(%{
          id: Schemas.id(),
          upstream_model: %Schema{type: :string, minLength: 1, maxLength: 256},
          field: %Schema{
            type: :string,
            enum: ParamCorrections.fields(),
            description: "undo only this field of the model's correction (default: all of them)"
          }
        }),
      required: [:org_id, :id, :upstream_model],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_providers.undo_correction",
    summary: "Undo a saved AI param correction",
    description: """
    Removes what the param self-heal saved for one upstream model of an openai provider (param_corrections: the
    max-tokens field, dropped params, the reasoning_effort sent), or only `field` of it, and clears what the nodes
    learned, so the next request goes out as the provider and catalog say. If the upstream still rejects the param,
    the self-heal corrects it again.
    """,
    permission: "ai:admin",
    scope: :org,
    input: Input,
    output: Provider,
    http: {:post, "/api/v1/orgs/:org_id/ai/providers/:id/param_corrections/undo"},
    risk: :write,
    toolset: :ai,
    undo: :none,
    examples: [
      %{
        input:
          Map.merge(Map.take(Schemas.ids(), [:org_id, :project_id, :id]), %{
            upstream_model: "gpt-5.1"
          }),
        output: Schemas.example(),
        note: "send gpt-5.1's params as configured again"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    t = opts[:target]

    with {:ok, {_prev, changes}} <-
           ParamCorrections.undo(t, input.id, input.upstream_model, input.field),
         {:ok, e} <- Providers.get(t, input.id),
         do: {:ok, Schemas.view(e), changes}
  end
end
