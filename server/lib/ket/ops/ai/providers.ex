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
      properties: Map.merge(Schemas.scope_properties(), Page.input()),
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
      properties: %{providers: %Schema{type: :array, items: Provider}, next: Page.next()}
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
    Paged by slug, `limit` (default 50) and `after`.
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
        output: %{providers: [Schemas.example()], next: nil},
        note: "the providers a project can use"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    entries = Providers.list(opts[:target])

    with {:ok, {page, next}} <-
           Ket.Repo.Page.list(entries, &Providers.sort_key/1, input.limit, input.after) do
      keys = Providers.keys(page)
      {:ok, %{providers: Enum.map(page, &Schemas.view(&1, keys)), next: next}}
    end
  end
end

defmodule Ket.Ops.AI.Providers.Get do
  @moduledoc "Op `ai_providers.get` (04 §4.1, §11)."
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
    with {:ok, e} <- Ket.AI.Providers.get(opts[:target], input.id), do: {:ok, Schemas.view(e)}
  end
end

defmodule Ket.Ops.AI.Providers.Create do
  @moduledoc "Op `ai_providers.create` (04 §4.1, §11, §18.1)."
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
         {:ok, e} <- Ket.AI.Providers.create(opts[:target], attrs, Schemas.created_by(actor)) do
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
           Ket.AI.Providers.update(opts[:target], input.id, attrs, Schemas.created_by(actor)),
         do: {:ok, Schemas.view(e), changes}
  end
end

defmodule Ket.Ops.AI.Providers.Delete do
  @moduledoc "Op `ai_providers.delete` (04 §4.1, §18.1)."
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
    with {:ok, e} <- Ket.AI.Providers.delete(opts[:target], input.id) do
      view = Schemas.view(e, %{})
      {:ok, view, %{slug: [view.slug, nil]}}
    end
  end
end

defmodule Ket.Ops.AI.Providers.Test do
  @moduledoc "Op `ai_providers.test` (04 §11): the test button."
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
    do: Ket.AI.Providers.test(opts[:target], input.id, input.timeout_ms || 5_000)
end

defmodule Ket.Ops.AI.Providers.Presets do
  @moduledoc "Op `ai_providers.presets` (04 §4.1): the shipped presets."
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
    Fireworks, vLLM, Ollama, LM Studio, Azure OpenAI, Bedrock Mantle): base_url, api_type, headers, auth and
    settings that ai_providers.create's `preset` prefills. A preset is never referenced after the provider exists.
    A base_url with a <placeholder> (host, resource, region) must be replaced.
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
  def run(_actor, _input, _opts), do: {:ok, %{presets: Ket.AI.Providers.presets()}}
end

defmodule Ket.Ops.AI.Providers.Resolve do
  @moduledoc "Op `ai_providers.resolve` (04 §2.2): how a direct model name resolves in an environment."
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
        on_client_abort: Ket.Ops.AI.AbortBehavior.schema(),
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
    model's direct access toggle (ai_direct_models.set). Errors: unknown_model (404), model_not_allowed (403, toggle
    off), no_healthy_target (503, provider disabled or without a key value here).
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
           Ket.AI.Providers.resolve_model(opts[:target].env_id, input.model) do
      {:ok,
       %{
         provider_id: p.id,
         owner: p.owner,
         slug: p.slug,
         api_type: p.api_type,
         base_url: p.base_url,
         upstream_model: r.upstream_model,
         on_client_abort: Ket.AI.AbortPolicy.view(r.on_client_abort),
         key_fingerprint: p.key_fingerprint
       }}
    end
  end
end
