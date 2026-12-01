defmodule Ket.Ops.AI.Schemas do
  @moduledoc false
  alias Ket.AI.{ParamCorrections, Providers}
  alias OpenApiSpex.Schema

  @ts "2026-03-01T10:00:00.000Z"
  @org "org_01h455vb4pex5vsknk084sn02q"
  @prj "prj_01h455vb4pex5vsknk084sn02q"
  @env "env_01h455vb4pex5vsknk084sn02q"
  @prv "prv_01h455vb4pex5vsknk084sn02q"
  @sec "sec_01h455vb4pex5vsknk084sn02q"

  def ids, do: %{org_id: @org, project_id: @prj, env_id: @env, id: @prv}

  # org_id always; project_id (or env_id) switches to project scope (04 §4.1, `Ket.Ops` resolve)
  def scope_properties,
    do: %{
      org_id: %Schema{type: :string, description: "Org id (`org_...`)"},
      project_id: %Schema{
        type: :string,
        description:
          "Project id (`prj_...`): project scope (its providers plus the inherited org ones); absent = org scope"
      },
      env_id: %Schema{
        type: :string,
        description:
          "an environment (`env_...`) of the project (implies project scope): create restricts the provider to it; " <>
            "update rotates the key or disables an org provider only there; list and test use it"
      }
    }

  def id, do: %Schema{type: :string, description: "provider id (`prv_...`)"}

  def api_type,
    do: %Schema{
      type: :string,
      enum: ["openrouter", "anthropic", "google", "openai", "custom"],
      description: "selects the adapter; custom = a project conversion script (04 §4.4)"
    }

  def headers,
    do: %Schema{
      type: :object,
      additionalProperties: %Schema{type: :string},
      description:
        "static extra headers (≤ 32); values may contain `{{apiKey}}`. Not secret: put credentials in api_key"
    }

  def settings,
    do: %Schema{
      type: :object,
      additionalProperties: false,
      properties: %{
        region: %Schema{type: :string, description: "compliance region tag (06 §5.13)"},
        api_version: %Schema{type: :string, description: "anthropic-version (default 2023-06-01)"},
        supports_responses: %Schema{type: :boolean},
        supports_rerank: %Schema{
          type: :boolean,
          description: "openai: the server exposes /rerank (Cohere/Jina/Voyage/vLLM shape)"
        },
        supports_video: %Schema{
          type: :boolean,
          description: "openai: the server exposes the OpenAI Videos job API"
        },
        supports_batch: %Schema{
          type: :boolean,
          description:
            "openai: the server has the OpenAI Batch API (default off); anthropic/google: false turns their native batch API off (batches then run emulated)"
        },
        image_route: %Schema{
          type: :string,
          enum: ["images", "chat"],
          description:
            "openrouter: images through /images/generations (default) or chat completions with modalities"
        },
        h2_ok: %Schema{type: :boolean},
        zdr: %Schema{
          type: :boolean,
          description: "zero data retention (OpenRouter provider.zdr routing filter)"
        },
        no_train: %Schema{
          type: :boolean,
          description: "the provider does not train on prompts (provider.data_collection: deny)"
        },
        supports_stream: %Schema{
          type: :boolean,
          description: "custom: the script has convertStream"
        },
        stream_batch_ms: %Schema{type: :integer, minimum: 1, maximum: 250},
        upstream_api: %Schema{
          type: :string,
          enum: ["auto", "chat", "responses"],
          description:
            "openai: the chat API sent upstream; auto (default) uses Responses on api.openai.com when a request has tools and reasoning_effort, chat completions otherwise"
        },
        max_tokens_param: %Schema{
          type: :string,
          enum: ["auto", "max_tokens", "max_completion_tokens"],
          description:
            "openai: the field the output cap goes out as; auto (default) = max_completion_tokens on api.openai.com, the client's field elsewhere. A model's catalog row overrides it"
        },
        drop_params: %Schema{
          type: :array,
          items: %Schema{type: :string, enum: ParamCorrections.droppable()},
          description:
            "openai: params never sent upstream (a model's catalog drop_params replaces this list)"
        },
        auto_correct_params: %Schema{
          type: :boolean,
          description:
            "openai: retry once with a param the upstream rejected renamed or dropped (default true)"
        },
        save_auto_corrections: %Schema{
          type: :boolean,
          description:
            "openai: save what a successful retry learned on the provider (param_corrections, default true)"
        },
        probe_path: %Schema{
          type: :string,
          description: "path of the test GET, overriding the apiType's"
        }
      }
    }

  def param_corrections,
    do: %Schema{
      type: :object,
      description:
        "openai: what the param self-heal saved per upstream model (undo with ai_providers.undo_correction)",
      additionalProperties: %Schema{
        type: :object,
        properties: %{
          max_tokens_param: %Schema{type: :string, enum: ["max_tokens", "max_completion_tokens"]},
          drop_params: %Schema{type: :array, items: %Schema{type: :string}},
          force_reasoning_effort: %Schema{type: :string},
          at: %Schema{type: :string, format: :"date-time"},
          warning: %Schema{type: :string, description: "the ket-warning of the healed request"}
        }
      }
    }

  def key_input,
    do: %{
      api_key: %Schema{
        type: :string,
        minLength: 1,
        maxLength: 8192,
        description:
          "the provider key (write-only): set for every environment the provider serves (or the target env_id); " <>
            "an org provider has one value for every project"
      },
      api_keys: %Schema{
        type: :object,
        additionalProperties: %Schema{type: :string, minLength: 1, maxLength: 8192},
        description: "per-environment keys `{env_id: key}` (project providers, write-only)"
      },
      api_key_secret: %Schema{
        type: :string,
        description:
          "use an existing project secret (name or `sec_` id) as the key (needs secrets:reveal)"
      }
    }

  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: @prv,
          org_id: @org,
          project_id: @prj,
          env_id: nil,
          owner: "project",
          slug: "openrouter",
          name: "OpenRouter",
          base_url: "https://openrouter.ai/api/v1",
          api_type: "openrouter",
          script_id: nil,
          headers: %{},
          auth: "default",
          settings: %{},
          param_corrections: %{},
          disabled: false,
          has_key: true,
          key: %{
            secret_id: @sec,
            secret_name: "ai_provider_openrouter_key",
            values: [%{env_id: @env, version: 1, fingerprint: "9f86d081", updated_at: @ts}]
          },
          overridden_by: nil,
          disabled_in: [],
          created_at: @ts,
          updated_at: @ts
        },
        extra
      )

  @doc false
  def view(%{row: r} = e, keys) do
    key = r.api_key_secret_id && Map.get(keys, r.api_key_secret_id)

    %{
      id: r.id,
      org_id: r.org_id,
      project_id: r.project_id,
      env_id: r.env_id,
      owner: e.owner,
      slug: r.slug,
      name: r.name,
      base_url: r.base_url,
      api_type: r.api_type,
      script_id: r.script_id,
      headers: r.headers || %{},
      auth: r.auth,
      settings: r.settings || %{},
      param_corrections: r.param_corrections || %{},
      disabled: r.disabled_at != nil,
      has_key: key != nil and key.values != [],
      key:
        key &&
          %{
            secret_id: r.api_key_secret_id,
            secret_name: key.name,
            values:
              Enum.map(key.values, &Map.take(&1, [:env_id, :version, :fingerprint, :updated_at]))
          },
      overridden_by: e.overridden_by,
      disabled_in: e.disabled_in,
      created_at: r.inserted_at,
      updated_at: r.updated_at
    }
  end

  def view(entry), do: view(entry, Providers.keys([entry]))

  @doc "The input map an Op passes on: the given fields minus the scope and id ones."
  def attrs(input, drop \\ []),
    do: Map.drop(Ket.Op.params(input), [:org_id, :project_id, :env_id, :id] ++ drop)

  def created_by(%Ket.Actor{kind: kind, id: id}), do: "#{kind}:#{id}"

  # a reused secret's plaintext goes to base_url: only for who may reveal it, never agent/MCP (as connector refs)
  def secret_ref_allowed(actor, attrs, target) do
    if not Map.has_key?(attrs, :api_key_secret) or
         (not Ket.Actor.model?(actor) and Ket.Authz.can?(actor, "secrets:reveal", target)),
       do: :ok,
       else:
         {:error,
          Ket.Error.new(:forbidden, "api_key_secret needs secrets:reveal (human actors only)", %{
            reason: "secret_refs"
          })}
  end
end

defmodule Ket.Ops.AI.Provider do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.AI.Schemas
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "AiProvider",
    type: :object,
    description: "a provider registry entry (04 §4.1); the apiKey is never part of it",
    properties: %{
      id: Schemas.id(),
      org_id: %Schema{type: :string},
      project_id: %Schema{type: :string, nullable: true, description: "null = org-level provider"},
      env_id: %Schema{
        type: :string,
        nullable: true,
        description: "null = every environment of the project"
      },
      owner: %Schema{type: :string, enum: ["org", "project"]},
      slug: %Schema{type: :string, description: "prefix of direct model names `<slug>/<model>`"},
      name: %Schema{type: :string},
      base_url: %Schema{type: :string},
      api_type: Schemas.api_type(),
      script_id: %Schema{type: :string, nullable: true},
      headers: Schemas.headers(),
      auth: %Schema{type: :string, enum: ["default", "none"]},
      settings: Schemas.settings(),
      param_corrections: Schemas.param_corrections(),
      disabled: %Schema{type: :boolean},
      has_key: %Schema{type: :boolean, description: "a key value exists (in some environment)"},
      key: %Schema{
        type: :object,
        nullable: true,
        description: "the key secret's metadata; never the value",
        properties: %{
          secret_id: %Schema{type: :string},
          secret_name: %Schema{type: :string},
          values: %Schema{
            type: :array,
            items: %Schema{
              type: :object,
              properties: %{
                env_id: %Schema{type: :string, nullable: true, description: "null for an org key"},
                version: %Schema{type: :integer},
                fingerprint: %Schema{type: :string, description: "8 hex chars of sha256(key)"},
                updated_at: %Schema{type: :string, format: :"date-time"}
              }
            }
          }
        }
      },
      overridden_by: %Schema{
        type: :string,
        nullable: true,
        description: "org provider under a project scope: the project provider with the same slug"
      },
      disabled_in: %Schema{
        type: :array,
        items: %Schema{type: :string, nullable: true},
        description:
          "org provider under a project scope: env ids the project disabled it in (null = all)"
      },
      created_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })
end
