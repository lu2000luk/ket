defmodule Ket.Ops.Cloudflare.Schemas do
  @moduledoc false
  # shared schemas, views and checks of the `cloudflare.*` and `cloudflare_destinations.*` Ops (28 §6.1, §6–§8)
  alias Ket.{Authz, Error}
  alias OpenApiSpex.Schema

  @ids %{
    org_id: "org_01h455vb4pex5vsknk084sn02q",
    env_id: "env_01h455vb4pex5vsknk084sn02q",
    id: "cfd_01h455vb4pex5vsknk084sn02q",
    logs_id: "cfd_01h455vb4pex5vsknk084sn02r",
    key_id: "key_01h455vb4pex5vsknk084sn02q",
    install: "int_01h455vb4pex5vsknk084sn02q",
    account: "9a7806061c88ada191ed06f989cc3dac"
  }

  def ids, do: @ids

  def str(d), do: %Schema{type: :string, description: d}
  def nstr(d), do: %Schema{type: :string, nullable: true, description: d}
  def int(d), do: %Schema{type: :integer, description: d}
  def bool(d), do: %Schema{type: :boolean, description: d}
  def nts(d), do: %Schema{type: :string, format: :"date-time", nullable: true, description: d}
  def org_id, do: str("Org id (`org_...`)")
  def env_id, do: str("Environment id (`env_...`)")
  def dest_id, do: str("destination id (`cfd_...`)")
  def signal(d), do: %Schema{type: :string, enum: ["traces", "logs"], description: d}

  def service_map,
    do: %Schema{
      type: :object,
      additionalProperties: %Schema{type: :string, minLength: 1, maxLength: 256},
      description:
        "worker (script) name to the service name Ket shows; a worker left out keeps its own `service.name`, else " <>
          "its script name"
    }

  def sample_ratio,
    do: %Schema{
      type: :number,
      minimum: 0,
      maximum: 1,
      description:
        "the share of traces (and of logs outside a trace) Ket keeps, after Cloudflare's own sampling; errors are " <>
          "always kept. 1 keeps everything"
    }

  def items_per_min(extra),
    do: %Schema{
      type: :integer,
      minimum: 1,
      maximum: 100_000_000,
      nullable: true,
      description:
        "spans or logs per minute before Ket answers 429 to Cloudflare; #{extra} the instance default " <>
          "(`KET_CLOUDFLARE_ITEMS_PER_MIN`, 200000)"
    }

  def silence_after_s(extra),
    do: %Schema{
      type: :integer,
      minimum: 0,
      maximum: 604_800,
      nullable: true,
      description:
        "seconds without a delivery after which the destination counts as silent (0 = never, for Workers with little " <>
          "traffic); #{extra} the instance default (`KET_CLOUDFLARE_SILENCE_AFTER_S`, 1800)"
    }

  def account_id,
    do: %Schema{
      type: :string,
      maxLength: 64,
      description: "the Cloudflare account; needed when the connection uses more than one"
    }

  def scripts(d),
    do: %Schema{
      type: :array,
      minItems: 1,
      maxItems: 50,
      items: %Schema{type: :string, minLength: 1, maxLength: 255},
      description: d
    }

  def delivery_states, do: ["ok", "waiting", "silent", "export_removed", "failing"]

  # -- token check and connection --------------------------------------------------------------------------------------

  def token,
    do: %Schema{
      type: :string,
      minLength: 8,
      maxLength: 512,
      description:
        "a Cloudflare API token (user or account-owned); the Global API Key is refused. Never echoed"
    }

  @features [
    destinations_read: "list the account's OTLP destinations",
    destinations_write: "create and change them",
    scripts_read: "list workers",
    scripts_write: "turn the export on for a worker",
    logpush_read: "list the account's Logpush jobs",
    logpush_write: "create account Logpush jobs",
    zone_logpush_read: "list a zone's Logpush jobs",
    zone_logpush_write: "create zone Logpush jobs",
    analytics_read: "read worker metrics"
  ]

  def check,
    do: %Schema{
      type: :object,
      description: "what a Cloudflare API token reaches",
      properties: %{
        kind: %Schema{
          type: :string,
          enum: ["user", "account"],
          description: "whose token it is: a user's, or owned by an account"
        },
        expires_at: nts("when the token stops working; null = never"),
        accounts: %Schema{
          type: :array,
          description: "the accounts it reaches",
          items: %Schema{
            type: :object,
            properties: %{id: str("account id"), name: nstr("account name; null when unknown")}
          }
        },
        zones: %Schema{
          type: :array,
          description: "the zones (domains) it reaches; empty without the permission Zone Read",
          items: %Schema{
            type: :object,
            properties: %{
              id: str("zone id"),
              name: nstr("domain name"),
              account_id: nstr("the zone's account")
            }
          }
        },
        truncated: bool("more accounts or zones exist than were listed"),
        can: %Schema{
          type: :object,
          description:
            "per feature: true (allowed in every account), false (refused), null (unknown). Ket never tests a write " <>
              "by writing, so a `*_write` is false or null",
          properties:
            Map.new(@features, fn {k, d} ->
              {k, %Schema{type: :boolean, nullable: true, description: d}}
            end)
        },
        missing: %Schema{
          type: :array,
          description: "the refused features with the permission to add to the token",
          items: %Schema{
            type: :object,
            properties: %{
              feature: str("a key of `can`"),
              permission: str("the permission, as Cloudflare's token page names it")
            }
          }
        },
        not_checked: %Schema{
          type: :array,
          description:
            "the reads that got no answer (null in `can`), with why: Cloudflare failed, or the check ran out of time",
          items: %Schema{
            type: :object,
            properties: %{
              feature: str("a key of `can`"),
              reason: str("what happened and what to do")
            }
          }
        }
      }
    }

  def check_example,
    do: %{
      kind: "user",
      expires_at: "2027-06-30T23:59:59Z",
      accounts: [%{id: @ids.account, name: "Shop"}],
      zones: [
        %{id: "023e105f4ecef8ad9ca31a8372d0c353", name: "example.com", account_id: @ids.account}
      ],
      truncated: false,
      can: %{
        destinations_read: true,
        destinations_write: nil,
        scripts_read: true,
        scripts_write: nil,
        logpush_read: false,
        logpush_write: false,
        zone_logpush_read: true,
        zone_logpush_write: nil,
        analytics_read: true
      },
      missing: [
        %{feature: "logpush_read", permission: "Account · Logs · Read"},
        %{feature: "logpush_write", permission: "Account · Logs · Edit"}
      ],
      not_checked: []
    }

  def connection,
    do: %Schema{
      type: :object,
      description: "a `cloudflare` integration install",
      properties: %{
        id: str("install id (`int_...`)"),
        name: str("install name"),
        org_id: str("its organization"),
        project_id: nstr("its project; null for an organization install"),
        status: %Schema{
          type: :string,
          enum: ["unknown", "ok", "degraded", "failing", "disabled"],
          description:
            "the health check every 5 minutes: failing after three failed checks in a row, degraded when the token " <>
              "expires soon (`KET_CLOUDFLARE_TOKEN_WARN_DAYS`, 7)"
        },
        failures: int("failed checks in a row"),
        last_error: nstr("why the last check failed or warned"),
        last_check_at: nts("the last health check"),
        enabled: bool("false = turned off"),
        token_set: bool("a token is stored; the token itself is never returned"),
        token_kind: nstr("user or account"),
        account_ids: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "the Cloudflare accounts it uses"
        },
        env_id: nstr("the environment Cloudflare data goes to by default"),
        rate_limit: %Schema{
          type: :object,
          nullable: true,
          description:
            "Cloudflare's API limit as this node last saw it (1,200 calls per 5 minutes for each user); null before a call",
          properties: %{
            remaining: %Schema{
              type: :integer,
              nullable: true,
              description: "calls left in the window"
            },
            reset_at: nts("when the window starts again"),
            paused_until: nts("after a 429 no call goes out before this time")
          }
        }
      }
    }

  def connection_example,
    do: %{
      id: @ids.install,
      name: "cloudflare",
      org_id: @ids.org_id,
      project_id: nil,
      status: "ok",
      failures: 0,
      last_error: nil,
      last_check_at: "2027-02-01T10:05:00Z",
      enabled: true,
      token_set: true,
      token_kind: "user",
      account_ids: [@ids.account],
      env_id: @ids.env_id,
      rate_limit: %{remaining: 1187, reset_at: "2027-02-01T10:10:00Z", paused_until: nil}
    }

  # -- destinations --------------------------------------------------------------------------------------------------

  def destination_example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: @ids.id,
          env_id: @ids.env_id,
          name: "ket-production-traces",
          signal: "traces",
          mode: "paste",
          integration_id: nil,
          cloudflare_ref: nil,
          endpoint: "https://ket.example.com/otlp/v1/traces",
          key_id: @ids.key_id,
          key_prefix: "ket_sk_4fQ2x",
          key_live: true,
          sample_ratio: 1.0,
          items_per_min: 200_000,
          items_per_min_default: true,
          service_map: %{"shop-api" => "api"},
          verified_at: "2027-02-01T10:01:00Z",
          last_delivery_at: "2027-02-01T10:05:12Z",
          last_error: nil,
          last_error_at: nil,
          account_id: nil,
          silence_after_s: 1800,
          silence_after_s_default: true,
          delivery: %{state: "ok", reason: nil, checklist: []},
          cloudflare: nil,
          counters: %{
            requests: 42,
            items: 1830,
            bytes: 912_004,
            rejected: 0,
            deduped: 1,
            sampled: 0,
            limited: 0
          },
          created_by: "mem_01h455vb4pex5vsknk084sn02q",
          created_at: "2027-02-01T10:00:00Z",
          updated_at: "2027-02-01T10:00:00Z"
        },
        extra
      )

  @doc "A destination Ket made at Cloudflare."
  def managed_example(extra \\ %{}),
    do:
      destination_example(
        Map.merge(
          %{
            mode: "api",
            integration_id: @ids.install,
            cloudflare_ref: "ket-production-traces",
            account_id: @ids.account,
            cloudflare: %{
              last_complete: "2027-02-01T10:05:10Z",
              last_error: nil,
              error: nil,
              problem: nil,
              workers: ["shop-api"],
              checked_at: "2027-02-01T10:05:30Z"
            }
          },
          extra
        )
      )

  @token "ket_sk_4fQ2xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"

  def created_example(extra \\ %{}),
    do:
      destination_example(
        Map.merge(
          %{
            verified_at: nil,
            last_delivery_at: nil,
            delivery: %{state: "waiting", reason: "No data has arrived yet.", checklist: []},
            service_map: %{},
            counters: %{
              requests: 0,
              items: 0,
              bytes: 0,
              rejected: 0,
              deduped: 0,
              sampled: 0,
              limited: 0
            },
            token: @token,
            header: "Bearer " <> @token
          },
          extra
        )
      )

  def with_token(view, token), do: Map.merge(view, %{token: token, header: "Bearer " <> token})

  # -- checks ----------------------------------------------------------------------------------------------------------

  @doc """
  The `cloudflare` install a destination or Logpush job is or gets linked to, or nil. Changing a linked one needs
  integrations:admin where the install lives (28 §21).
  """
  def link(_actor, _target, nil), do: {:ok, nil}

  def link(actor, target, ref) do
    with {:ok, i} <- Ket.Cloudflare.install(target, ref) do
      scope =
        Map.reject(%{org_id: i.org_id, project_id: i.project_id, env_id: i.env_id}, fn {_, v} ->
          is_nil(v)
        end)

      if Authz.can?(actor, "integrations:admin", scope),
        do: {:ok, i},
        else:
          {:error,
           Error.new(
             :forbidden,
             "This uses the Cloudflare connection #{i.name}: changing it needs integrations:admin there.",
             %{permission: "integrations:admin"}
           )}
    end
  end

  @doc "A linked destination's check by its stored install; one whose install is gone is a plain destination."
  def may_change(_actor, _target, %{integration_id: nil}), do: :ok

  def may_change(actor, target, %{integration_id: id}) do
    case link(actor, target, id) do
      {:ok, _} -> :ok
      {:error, %{code: :not_found}} -> :ok
      error -> error
    end
  end

  @doc "Changes Cloudflare too, so it cannot be one call of a batch that is undone as a whole."
  def alone,
    do:
      {:error,
       Error.new(
         :invalid_input,
         "This call changes Cloudflare, which a batch cannot undo: make it on its own.",
         %{reason: "not_in_transaction"}
       )}

  @doc "Minting a bound key needs keys:write too, and is not for a caller limited by its own key's grants."
  def may_mint(%{grants: g}, _target) when is_map(g),
    do:
      {:error,
       Error.new(
         :forbidden,
         "An API key with grants cannot issue this key, which would reach further than its grants."
       )}

  def may_mint(actor, target) do
    if Authz.can?(actor, "keys:write", target),
      do: :ok,
      else:
        {:error,
         Error.new(:forbidden, "This issues an API key, which needs keys:write.", %{
           permission: "keys:write"
         })}
  end
end

defmodule Ket.Ops.Cloudflare.Destination do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Cloudflare.Schemas, as: S
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "CloudflareDestination",
    type: :object,
    description: "a Cloudflare OTLP destination that delivers to Ket",
    properties: %{
      id: S.str("`cfd_` id"),
      env_id: S.str("the environment its data goes to"),
      name: S.str("the destination's name at Cloudflare, used in the worker's Wrangler config"),
      signal:
        S.signal("what it carries: a Cloudflare destination takes traces or logs, not both"),
      mode: %Schema{
        type: :string,
        enum: ["paste", "api", "tail"],
        description:
          "paste: entered at Cloudflare by hand; api: made through Cloudflare's API; tail: a Tail Worker sends to it"
      },
      integration_id: S.nstr("the Cloudflare connection it uses; null for a pasted one"),
      cloudflare_ref: S.nstr("its id at Cloudflare, when Ket made or adopted it there"),
      account_id: S.nstr("the Cloudflare account it is in; null for a pasted one"),
      endpoint: S.str("the OTLP endpoint to enter at Cloudflare"),
      key_id: S.str("its secret key, which works for this destination only"),
      key_prefix: S.nstr("the first 12 characters of the key's token"),
      key_live: S.bool("false: the key is revoked or expired, so Cloudflare gets 401"),
      sample_ratio: S.sample_ratio(),
      items_per_min: S.int("spans or logs per minute before Ket answers 429"),
      items_per_min_default: S.bool("the limit is the instance default"),
      service_map: S.service_map(),
      verified_at:
        S.nts("the first request that arrived, Cloudflare's empty test included; null = none yet"),
      last_delivery_at:
        S.nts("the last stored delivery, written every `KET_CLOUDFLARE_FLUSH_S` (60)"),
      last_error: S.nstr("why Ket last refused a delivery"),
      last_error_at: S.nts("when that was"),
      silence_after_s:
        S.int("seconds without a delivery after which it counts as silent; 0 = never"),
      silence_after_s_default: S.bool("that is the instance default"),
      delivery: %Schema{
        type: :object,
        description: "whether data arrives, from Ket's and Cloudflare's side",
        properties: %{
          state: %Schema{
            type: :string,
            enum: S.delivery_states(),
            description:
              "waiting: nothing arrived yet; silent: nothing for silence_after_s; export_removed: a deploy took it " <>
                "out of a Worker; failing: Cloudflare reports an error, or it is gone or changed there"
          },
          reason: S.nstr("why, and what to do; null when ok"),
          checklist: %Schema{
            type: :array,
            items: %Schema{type: :string},
            description:
              "what to check when nothing arrived within `KET_CLOUDFLARE_FIRST_DELIVERY_H` (24) hours"
          }
        }
      },
      cloudflare: %Schema{
        type: :object,
        nullable: true,
        description:
          "Cloudflare's side, read every 5 minutes with the connection's health check; null for a pasted one",
        properties: %{
          last_complete: S.nts("the last delivery Cloudflare counts as done"),
          last_error: S.nts("the last one that failed"),
          error: S.nstr("why, in Cloudflare's words"),
          problem: S.nstr("what is wrong with it there: deleted, turned off, another address"),
          workers: %Schema{
            type: :array,
            items: %Schema{type: :string},
            description: "the Workers that name it"
          },
          checked_at: S.nts("when that was read")
        }
      },
      counters: %Schema{
        type: :object,
        description: "totals since it was created, written every `KET_CLOUDFLARE_FLUSH_S` (60)",
        properties: %{
          requests: S.int("requests received"),
          items: S.int("spans or logs stored"),
          bytes: S.int("bytes received, as sent"),
          rejected:
            S.int(
              "items Ket could not take (malformed ids, over a limit, dropped by the PII policy)"
            ),
          deduped: S.int("repeated requests recognised and not stored again"),
          sampled: S.int("items left out by sample_ratio"),
          limited: S.int("items refused with 429 over items_per_min")
        }
      },
      created_by: S.nstr("the member who created it (`mem_...`)"),
      created_at: %Schema{type: :string, format: :"date-time", description: "creation time"},
      updated_at: %Schema{type: :string, format: :"date-time", description: "last change"},
      token:
        S.str(
          "the key's token: only in the create and rotate_key results of a destination without a connection, shown once"
        ),
      header:
        S.str(
          "the value of the Authorization header to enter at Cloudflare, shown once with token"
        )
    }
  })
end

defmodule Ket.Ops.Cloudflare.TokenCheck do
  @moduledoc "Op `cloudflare.token_check` (28 §8.3)."
  alias Ket.Cloudflare.TokenCheck
  alias Ket.Ops.Cloudflare.Schemas, as: S

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CloudflareTokenCheckInput",
      type: :object,
      properties: %{
        org_id: S.org_id(),
        token: S.token(),
        account_id: %OpenApiSpex.Schema{
          type: :string,
          maxLength: 64,
          description: "the account of an account-owned token that cannot list its account"
        }
      },
      required: [:org_id, :token],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(Map.put(S.check(), :title, "CloudflareTokenCheckOutput"))
  end

  use Ket.Op,
    name: "cloudflare.token_check",
    summary: "Check a Cloudflare API token",
    description: """
    Verifies a Cloudflare API token with Cloudflare and answers what it reaches: the kind (user or account), when it
    expires, its accounts and zones, and per feature whether its permissions allow it (can), with the permission to
    add for each one that is missing. Each feature is probed with one harmless read; a write is never tried, so it
    shows null when only the read is known. The Global API Key is refused (reason global_api_key), as are revoked,
    disabled and expired tokens. Stores nothing; the token is never echoed. Receiving Workers traces and logs needs
    no token at all: see cloudflare_destinations.create.
    """,
    permission: "integrations:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/cloudflare/token-check"},
    risk: :read,
    exposure: [:rest, :mcp],
    sensitive_inputs: [:token],
    toolset: :integrations,
    examples: [
      %{
        input: %{org_id: S.ids().org_id, token: "cfut_exampleexampleexampleexampleexample"},
        output: S.check_example(),
        note: "a user token without the Logs permission"
      }
    ]

  @impl true
  def run(_actor, input, _opts),
    do: TokenCheck.run(input.token, account_id: input.account_id)
end

defmodule Ket.Ops.Cloudflare.Connect do
  @moduledoc "Op `cloudflare.connect` (28 §8.4): stores a checked token as a `cloudflare` install of the org."
  alias Ket.Cloudflare.TokenCheck
  alias Ket.Ops.Cloudflare.Schemas, as: S
  alias Ket.Ops.Integrations.Schemas, as: I
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CloudflareConnectInput",
      type: :object,
      properties: %{
        org_id: S.org_id(),
        token: S.token(),
        id: %Schema{
          type: :string,
          description:
            "an existing Cloudflare connection (id or name): replaces its token; the new one must reach its accounts"
        },
        name: %Schema{
          type: :string,
          maxLength: 63,
          description: "name of a new connection (default cloudflare)"
        },
        account_ids: %Schema{
          type: :array,
          maxItems: 200,
          items: %Schema{type: :string, maxLength: 64},
          description:
            "the accounts to use (default: every account the token reaches), at most `KET_CLOUDFLARE_MAX_ACCOUNTS` (20)"
        },
        env_id: %Schema{
          type: :string,
          description: "the environment (`env_...`) Cloudflare data goes to by default"
        }
      },
      required: [:org_id, :token],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CloudflareConnectOutput",
      type: :object,
      properties: %{connection: S.connection(), check: S.check()}
    })
  end

  use Ket.Op,
    name: "cloudflare.connect",
    summary: "Connect Cloudflare with an API token",
    description: """
    Checks a Cloudflare API token like cloudflare.token_check, then stores it in the vault as a cloudflare
    integration of the organization, usable by every project. With id it replaces the token of an existing
    connection (rotation): the new token must reach the accounts the connection uses. Refused tokens are
    invalid_input with the reason. The connection is checked every five minutes. Audited without the token.
    """,
    permission: "integrations:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/cloudflare/connect"},
    risk: :write,
    exposure: [:rest],
    toolset: :integrations,
    sensitive_inputs: [:token],
    examples: [
      %{
        input: %{
          org_id: S.ids().org_id,
          token: "cfut_exampleexampleexampleexampleexample",
          env_id: S.ids().env_id
        },
        output: %{connection: S.connection_example(), check: S.check_example()},
        note: "a new connection for every account of the token"
      }
    ]

  # Cloudflare is called before (outside) the Op's transaction
  @impl true
  def prepare(_actor, input, opts) do
    with {:ok, check} <- check(input), do: {:ok, Keyword.put(opts, :cloudflare_check, check)}
  end

  @impl true
  def run(actor, input, opts) do
    attrs = Map.take(Map.from_struct(input), [:token, :id, :name, :account_ids, :env_id])

    with {:ok, check} <-
           opts[:cloudflare_check] |> then(&if(&1, do: {:ok, &1}, else: check(input))),
         {:ok, i, changes} <-
           Ket.Cloudflare.connect(opts[:target], attrs, check, I.created_by(actor)) do
      {:ok, %{connection: Ket.Cloudflare.connection_view(i), check: check}, changes}
    end
  end

  defp check(input),
    do: TokenCheck.run(input.token, account_id: List.first(input.account_ids || []))
end

defmodule Ket.Ops.Cloudflare.Status do
  @moduledoc "Op `cloudflare.status` (28 §7)."
  alias Ket.Cloudflare.{Destinations, LogpushJobs, WorkerExports}
  alias Ket.Ops.Cloudflare.Destination
  alias Ket.Ops.Cloudflare.Schemas, as: S
  alias Ket.Ops.CloudflareLogpush.Job
  alias Ket.Ops.CloudflareLogpush.Schemas, as: L
  alias Ket.Ops.Integrations.Schemas, as: I
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CloudflareStatusInput",
      type: :object,
      properties:
        Map.put(I.scope_properties(), :id, S.str("the Cloudflare connection (`int_...` or name)")),
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CloudflareStatusOutput",
      type: :object,
      properties: %{
        connection: S.connection(),
        destinations: %Schema{
          type: :array,
          items: Destination,
          description: "the destinations that use this connection, in every environment"
        },
        logpush_jobs: %Schema{
          type: :array,
          items: Job,
          description: "the Logpush jobs that use it, in every environment"
        },
        workers: %Schema{
          type: :array,
          description: "the Workers whose export Ket turned on, as last checked",
          items: %Schema{
            type: :object,
            properties: %{
              script: S.str("the Worker's name"),
              account_id: S.str("its Cloudflare account"),
              state: %Schema{
                type: :string,
                enum: ["exporting", "removed", "gone"],
                description: "removed: a deploy dropped the export; gone: the Worker was deleted"
              },
              removed_at: S.nts("when Ket saw that a deploy dropped it"),
              checked_at: S.nts("the last check")
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "cloudflare.status",
    summary: "State of a Cloudflare connection",
    description: """
    One Cloudflare connection: its health (failing after three failed checks in a row, degraded when the token
    expires soon, or when Cloudflare reports a problem with what Ket manages there), the accounts it uses, what is
    left of Cloudflare's API limit, and what Ket created with it: the destinations and Logpush jobs with their
    delivery state, and the Workers whose export it turned on. cloudflare.remove takes all of that away again. Pasted destinations have no connection: cloudflare_destinations.list shows
    those of an environment. Calls nothing at Cloudflare; integrations.check_now runs the check at once.
    """,
    permission: "integrations:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/cloudflare/connections/:id"},
    risk: :read,
    toolset: :integrations,
    examples: [
      %{
        input: %{org_id: S.ids().org_id, id: "cloudflare"},
        output: %{
          connection: S.connection_example(),
          destinations: [
            S.managed_example()
          ],
          logpush_jobs: [L.api_example()],
          workers: [
            %{
              script: "shop-api",
              account_id: S.ids().account,
              state: "exporting",
              removed_at: nil,
              checked_at: "2027-02-01T10:05:30Z"
            }
          ]
        },
        note: "a healthy connection with one destination"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, i} <- Ket.Cloudflare.install(opts[:target], input.id) do
      {:ok,
       %{
         connection: Ket.Cloudflare.connection_view(i),
         destinations: i.id |> Destinations.of_install() |> Destinations.views(),
         logpush_jobs: i.id |> LogpushJobs.of_install() |> LogpushJobs.views(),
         workers:
           for(
             w <- WorkerExports.managed(i.id),
             do: %{
               script: w.script,
               account_id: w.account_id,
               state: to_string(w.state),
               removed_at: w.removed_at,
               checked_at: w.checked_at
             }
           )
       }}
    end
  end
end

defmodule Ket.Ops.CloudflareDestinations.List do
  @moduledoc "Op `cloudflare_destinations.list` (28 §6)."
  alias Ket.Cloudflare.{Destinations, Remote}
  alias Ket.Ops.Cloudflare.Destination
  alias Ket.Ops.Cloudflare.Schemas, as: S
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CloudflareDestinationsListInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          env_id: S.env_id(),
          signal: S.signal("only this signal"),
          integration:
            S.str(
              "a Cloudflare connection (id or name): only its destinations, and with them (first page) the " <>
                "`unmanaged` ones"
            )
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CloudflareDestinationsListOutput",
      type: :object,
      properties: %{
        destinations: %Schema{
          type: :array,
          items: Destination,
          description: "the destinations, oldest first"
        },
        next: Page.next(),
        unmanaged: %Schema{
          type: :array,
          nullable: true,
          description:
            "destinations at Cloudflare that cloudflare_destinations.adopt can take over; null without integration",
          items: %Schema{
            type: :object,
            properties: %{
              account_id: S.str("the Cloudflare account"),
              name: S.str("its name"),
              signal: S.nstr("traces or logs; null for a kind Ket does not take"),
              enabled: S.bool("it is turned on"),
              workers: %Schema{
                type: :array,
                items: %Schema{type: :string},
                description: "the Workers that name it"
              }
            }
          }
        },
        unmanaged_truncated:
          S.bool("more exist at Cloudflare than were read (`KET_CLOUDFLARE_API_MAX_PAGES`)")
      }
    })
  end

  use Ket.Op,
    name: "cloudflare_destinations.list",
    summary: "List Cloudflare destinations",
    description: """
    The Cloudflare OTLP destinations that deliver Workers traces and logs to this environment, oldest first, `limit`
    per page (pass `next` as `after`): name at Cloudflare, signal, endpoint, key, sampling and limit, when the first
    request arrived (verified_at), whether data still arrives (delivery), the last delivery and error, and the
    totals of stored, rejected, repeated, sampled and refused items. With integration only those of that connection,
    and what its accounts have at Cloudflare that sends to this Ket without being managed by it (unmanaged), which
    cloudflare_destinations.adopt takes over.
    """,
    permission: "integrations:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/cloudflare/destinations"},
    risk: :read,
    page_items: :destinations,
    toolset: :integrations,
    examples: [
      %{
        input: %{env_id: S.ids().env_id},
        output: %{
          destinations: [S.destination_example()],
          next: nil,
          unmanaged: nil,
          unmanaged_truncated: false
        },
        note: "one destination for traces"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]

    o = [
      signal: input.signal && String.to_existing_atom(input.signal),
      limit: input.limit,
      after: input.after
    ]

    with {:ok, install} <- S.link(actor, t, input.integration),
         o = Keyword.put(o, :integration_id, install && install.id),
         {:ok, {rows, next}} <- Destinations.list(t.env_id, o),
         {:ok, unmanaged, cut?} <- unmanaged(install, input) do
      {:ok,
       %{
         destinations: Destinations.views(rows),
         next: next,
         unmanaged: unmanaged,
         unmanaged_truncated: cut?
       }}
    end
  end

  defp unmanaged(install, %{after: next}) when install == nil or next != nil,
    do: {:ok, nil, false}

  defp unmanaged(install, _input), do: Remote.unmanaged(install)
end

defmodule Ket.Ops.CloudflareDestinations.Get do
  @moduledoc "Op `cloudflare_destinations.get` (28 §6)."
  alias Ket.Cloudflare.Destinations
  alias Ket.Ops.Cloudflare.Destination
  alias Ket.Ops.Cloudflare.Schemas, as: S

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CloudflareDestinationsGetInput",
      type: :object,
      properties: %{env_id: S.env_id(), id: S.dest_id()},
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "cloudflare_destinations.get",
    summary: "Get a Cloudflare destination",
    description: """
    One Cloudflare destination: its settings, whether data arrives (delivery, with what to check when nothing does),
    the last delivery and error, Cloudflare's side of it, and its totals. Never its key's token.
    """,
    permission: "integrations:read",
    scope: :environment,
    input: Input,
    output: Destination,
    http: {:get, "/api/v1/environments/:env_id/cloudflare/destinations/:id"},
    risk: :read,
    toolset: :integrations,
    examples: [
      %{
        input: %{env_id: S.ids().env_id, id: S.ids().id},
        output: S.destination_example(),
        note: "a destination that receives traces"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, d} <- Destinations.get(opts[:target].env_id, input.id),
         do: {:ok, Destinations.view(d)}
  end
end

defmodule Ket.Ops.CloudflareDestinations.Create do
  @moduledoc "Op `cloudflare_destinations.create` (28 §6.2, §8.4)."
  alias Ket.Cloudflare.{Destinations, Remote}
  alias Ket.Ops.Cloudflare.Destination
  alias Ket.Ops.Cloudflare.Schemas, as: S
  alias Ket.Ops.Keys.Schemas, as: KeySchemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CloudflareDestinationsCreateInput",
      type: :object,
      properties: %{
        env_id: S.env_id(),
        signals: %Schema{
          type: :array,
          minItems: 1,
          maxItems: 2,
          uniqueItems: true,
          items: S.signal("a signal"),
          description: "one destination is made for each (default both)"
        },
        name: %Schema{
          type: :string,
          maxLength: 57,
          description:
            "start of the names at Cloudflare: `<name>-traces`, `<name>-logs` (a-z, 0-9 and -; default ket-<env slug>)"
        },
        integration: %Schema{
          type: :string,
          description:
            "a Cloudflare connection (id or name): Ket makes the destinations at Cloudflare with it. Needs " <>
              "integrations:admin where it lives"
        },
        account_id: S.account_id(),
        silence_after_s: S.silence_after_s("absent:"),
        sample_ratio: S.sample_ratio(),
        items_per_min: S.items_per_min("absent:"),
        service_map: S.service_map()
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CloudflareDestinationsCreateOutput",
      type: :object,
      properties: %{
        destinations: %Schema{
          type: :array,
          items: Destination,
          description:
            "the new destinations; without integration with token and header, shown once"
        }
      }
    })
  end

  use Ket.Op,
    name: "cloudflare_destinations.create",
    summary: "Create Cloudflare destinations",
    description: """
    Prepares this environment to receive Cloudflare Workers traces and logs: one destination per signal, each with
    its own secret key that works for that destination only (no other endpoint, no API). Returns what to enter at
    Cloudflare under Observability > Destinations: name, type, endpoint and the Authorization header (header), which
    is shown once. With integration (a Cloudflare connection) Ket makes them at Cloudflare itself, all or none, and
    there is nothing to paste: no token comes back. Then have the Workers name them: cloudflare_workers.enable, or
    the Wrangler snippet of cloudflare_destinations.guide. Without integration nothing changes at Cloudflare and no
    Cloudflare token is needed. Needs keys:write too.
    """,
    permission: "integrations:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/cloudflare/destinations"},
    risk: :write,
    toolset: :integrations,
    # the key must never reach a model's context
    exposure: [:rest],
    secret_output: true,
    undo: {:inverse, "cloudflare_destinations.delete"},
    examples: [
      %{
        input: %{env_id: S.ids().env_id},
        output: %{
          destinations: [
            S.created_example(),
            S.created_example(%{
              id: S.ids().logs_id,
              key_id: "key_01h455vb4pex5vsknk084sn02r",
              name: "ket-production-logs",
              signal: "logs",
              endpoint: "https://ket.example.com/otlp/v1/logs"
            })
          ]
        },
        note: "traces and logs with the default names"
      },
      %{
        input: %{env_id: S.ids().env_id, signals: ["traces"], integration: "cloudflare"},
        output: %{
          destinations: [
            S.managed_example(%{
              verified_at: "2027-02-01T10:00:01Z",
              last_delivery_at: nil,
              delivery: %{state: "waiting", reason: "No data has arrived yet.", checklist: []}
            })
          ]
        },
        note: "made at Cloudflare with a connection"
      }
    ]

  # Cloudflare is called before (outside) the Op's transaction: it tests the new key while it saves the destination
  @impl true
  def prepare(_actor, %{integration: nil}, opts), do: {:ok, opts}

  def prepare(actor, input, opts) do
    t = opts[:target]

    with :ok <- S.may_mint(actor, t),
         {:ok, install} <- S.link(actor, t, input.integration),
         {:ok, made} <- Remote.create(t, install, attrs(input, actor)),
         do: {:ok, Keyword.put(opts, :cloudflare_made, made)}
  end

  @impl true
  def run(actor, %{integration: nil} = input, opts) do
    t = opts[:target]

    with :ok <- S.may_mint(actor, t),
         :ok <- no_account(input),
         {:ok, made} <- Destinations.create(t, attrs(input, actor)) do
      {rows, tokens} = Enum.unzip(made)
      views = rows |> Destinations.views() |> Enum.zip_with(tokens, &S.with_token/2)
      {:ok, %{destinations: views}, %{created: created(rows)}}
    end
  end

  def run(_actor, _input, opts) do
    case opts[:cloudflare_made] do
      nil ->
        S.alone()

      made ->
        {rows, requests} = Enum.unzip(made)

        {:ok, %{destinations: Destinations.views(rows)},
         %{created: created(rows), cloudflare_request_id: [nil, requests]}}
    end
  end

  defp created(rows), do: [nil, Enum.map(rows, &"#{&1.id} #{&1.name}")]

  defp no_account(%{account_id: nil}), do: :ok

  defp no_account(_input),
    do:
      {:error,
       Ket.Error.new(
         :invalid_input,
         "account_id only means something with integration, the Cloudflare connection to use."
       )}

  defp attrs(input, actor),
    do: %{
      signals: input.signals && Enum.map(input.signals, &String.to_existing_atom/1),
      name: input.name,
      account_id: input.account_id,
      silence_after_s: input.silence_after_s,
      sample_ratio: input.sample_ratio,
      items_per_min: input.items_per_min,
      service_map: input.service_map,
      created_by: KeySchemas.creator_member(actor)
    }
end

defmodule Ket.Ops.CloudflareDestinations.Update do
  @moduledoc "Op `cloudflare_destinations.update` (28 §5.2, §5.4)."
  alias Ket.Cloudflare.Destinations
  alias Ket.Ops.Cloudflare.Destination
  alias Ket.Ops.Cloudflare.Schemas, as: S

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CloudflareDestinationsUpdateInput",
      type: :object,
      properties: %{
        env_id: S.env_id(),
        id: S.dest_id(),
        sample_ratio: S.sample_ratio(),
        items_per_min: S.items_per_min("null ="),
        silence_after_s: S.silence_after_s("null ="),
        service_map: S.service_map()
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "cloudflare_destinations.update",
    summary: "Update a Cloudflare destination",
    description: """
    Changes how Ket treats a destination's data: sample_ratio (the share of traces kept; errors always stay),
    items_per_min (null = the instance default), service_map (worker name to service name; replaces the whole
    map) and silence_after_s, after which a destination without deliveries counts as silent. Applies on every node within seconds and only to data that arrives after it. The name and signal are fixed
    because Cloudflare refers to them: create a new destination instead.
    """,
    permission: "integrations:write",
    scope: :environment,
    input: Input,
    output: Destination,
    http: {:patch, "/api/v1/environments/:env_id/cloudflare/destinations/:id"},
    risk: :write,
    toolset: :integrations,
    confirm: :production,
    examples: [
      %{
        input: %{
          env_id: S.ids().env_id,
          id: S.ids().id,
          sample_ratio: 0.25,
          service_map: %{"shop-api" => "api"}
        },
        output: S.destination_example(%{sample_ratio: 0.25}),
        note: "keep a quarter of the traces and rename a service"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]

    attrs =
      input
      |> Ket.Op.params()
      |> Map.take([:sample_ratio, :items_per_min, :service_map, :silence_after_s])
      |> Map.merge(Ket.Op.nulls(opts, [:items_per_min, :silence_after_s]))

    with {:ok, d} <- Destinations.get(t.env_id, input.id),
         :ok <- S.may_change(actor, t, d),
         {:ok, d, changes} <- Destinations.update(d, attrs) do
      {:ok, Destinations.view(d), changes}
    end
  end
end

defmodule Ket.Ops.CloudflareDestinations.RotateKey do
  @moduledoc "Op `cloudflare_destinations.rotate_key` (28 §6.3)."
  alias Ket.Cloudflare.{Destinations, Remote}
  alias Ket.Ops.Cloudflare.Destination
  alias Ket.Ops.Cloudflare.Schemas, as: S
  alias Ket.Ops.Keys.Schemas, as: KeySchemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CloudflareDestinationsRotateKeyInput",
      type: :object,
      properties: %{
        env_id: S.env_id(),
        id: S.dest_id(),
        grace_s: %Schema{
          type: :integer,
          minimum: 0,
          maximum: 2_592_000,
          description:
            "how long the old key keeps working (default 86400 = 1 day, at most 30 days); 0 = it stops now"
        }
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "cloudflare_destinations.rotate_key",
    summary: "Rotate the key of a Cloudflare destination",
    description: """
    Issues a new key for the destination and returns it once (token, and header to enter at Cloudflare). The old key
    works for grace_s more seconds (default one day), so nothing is lost while the header is changed at Cloudflare;
    a revoked or expired key is replaced at once. For a destination Ket manages at Cloudflare it writes the header
    there itself, returns no token, and ends the old key as soon as data arrives with the new one; this also corrects
    its URL and turns it on again. Needs keys:write too.
    """,
    permission: "integrations:write",
    scope: :environment,
    input: Input,
    output: Destination,
    http: {:post, "/api/v1/environments/:env_id/cloudflare/destinations/:id/rotate-key"},
    risk: :write,
    toolset: :integrations,
    exposure: [:rest],
    secret_output: true,
    examples: [
      %{
        input: %{env_id: S.ids().env_id, id: S.ids().id, grace_s: 3600},
        output:
          S.destination_example()
          |> Map.put(:key_id, "key_01h455vb4pex5vsknk084sn02s")
          |> S.with_token("ket_sk_4fQ2xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"),
        note: "the old key works one more hour"
      }
    ]

  @impl true
  def prepare(actor, input, opts) do
    t = opts[:target]

    with :ok <- S.may_mint(actor, t),
         {:ok, d} <- Destinations.get(t.env_id, input.id),
         :ok <- S.may_change(actor, t, d),
         install when install != nil <- Remote.install(d),
         {:ok, new, req} <- Remote.rotate(d, install, t, grace(input), member(actor)) do
      {:ok, Keyword.put(opts, :cloudflare_rotated, {d, new, req})}
    else
      nil -> {:ok, opts}
      error -> error
    end
  end

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]

    with nil <- opts[:cloudflare_rotated],
         :ok <- S.may_mint(actor, t),
         {:ok, d} <- Destinations.get(t.env_id, input.id),
         :ok <- S.may_change(actor, t, d),
         nil <- Remote.install(d),
         {:ok, new, token} <- Destinations.rotate_key(d, t, grace(input), member(actor)) do
      {:ok, new |> Destinations.view() |> S.with_token(token), %{key_id: [d.key_id, new.key_id]}}
    else
      {%{} = d, new, req} ->
        {:ok, Destinations.view(new),
         %{key_id: [d.key_id, new.key_id], cloudflare_request_id: [nil, req]}}

      {:error, _} = error ->
        error

      _install ->
        S.alone()
    end
  end

  defp grace(input), do: input.grace_s || Remote.default_grace_s()
  defp member(actor), do: KeySchemas.creator_member(actor)
end

defmodule Ket.Ops.CloudflareDestinations.Delete do
  @moduledoc "Op `cloudflare_destinations.delete` (28 §6.3, §8.4)."
  alias Ket.Cloudflare.{Destinations, Remote}
  alias Ket.Ops.Cloudflare.Destination
  alias Ket.Ops.Cloudflare.Schemas, as: S

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CloudflareDestinationsDeleteInput",
      type: :object,
      properties: %{
        env_id: S.env_id(),
        id: S.dest_id(),
        ket_only:
          S.bool(
            "delete it in Ket only and leave Cloudflare as it is (default false), for one whose token no longer works"
          )
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "cloudflare_destinations.delete",
    summary: "Delete a Cloudflare destination",
    description: """
    Deletes the destination in Ket and revokes its key at once, an old key still in its grace included: Cloudflare's
    next delivery gets 401 and its data is lost. The traces and logs already stored stay. One that Ket manages is
    deleted at Cloudflare too, after the Workers whose export Ket turned on stop naming it; if that fails nothing is
    deleted in Ket and the call can be repeated (ket_only skips Cloudflare). A pasted destination stays at
    Cloudflare: remove it there, and its name from the Worker's Wrangler config.
    """,
    permission: "integrations:delete",
    scope: :environment,
    input: Input,
    output: Destination,
    http: {:delete, "/api/v1/environments/:env_id/cloudflare/destinations/:id"},
    risk: :destructive,
    toolset: :integrations,
    confirm: :destructive,
    undo: :irreversible,
    examples: [
      %{
        input: %{env_id: S.ids().env_id, id: S.ids().id},
        output: S.destination_example(%{key_live: false}),
        note: "stop taking traces from Cloudflare"
      }
    ]

  @impl true
  def prepare(actor, input, opts) do
    t = opts[:target]

    with {:ok, d} <- Destinations.get(t.env_id, input.id),
         :ok <- S.may_change(actor, t, d),
         install when install != nil <- managed(input, d),
         {:ok, requests} <- Remote.delete(d, install, t) do
      {:ok, Keyword.put(opts, :cloudflare_deleted, {d, requests})}
    else
      nil -> {:ok, opts}
      error -> error
    end
  end

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]

    with nil <- opts[:cloudflare_deleted],
         {:ok, d} <- Destinations.get(t.env_id, input.id),
         :ok <- S.may_change(actor, t, d),
         nil <- managed(input, d),
         :ok <- Destinations.delete(d, t) do
      {:ok, Destinations.view(d), %{deleted: [d.id, nil]}}
    else
      {d, requests} when is_list(requests) ->
        {:ok, Destinations.view(d),
         %{deleted: [d.id, nil], cloudflare_request_id: [nil, requests]}}

      {:error, _} = error ->
        error

      _install ->
        S.alone()
    end
  end

  defp managed(%{ket_only: true}, _d), do: nil
  defp managed(_input, d), do: Remote.install(d)
end

defmodule Ket.Ops.CloudflareDestinations.Guide do
  @moduledoc "Op `cloudflare_destinations.guide` (28 §8.2)."
  alias Ket.Cloudflare.Destinations
  alias Ket.Ops.Cloudflare.Schemas, as: S
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CloudflareDestinationsGuideInput",
      type: :object,
      properties: %{
        env_id: S.env_id(),
        id: S.str("one destination (default: the newest of each signal)"),
        persist: %Schema{
          type: :boolean,
          description: "Cloudflare stores the data too (default false: it is kept in Ket only)"
        },
        head_sampling_rate: %Schema{
          type: :number,
          minimum: 0,
          maximum: 1,
          description: "the share of requests Cloudflare exports (default 1)"
        },
        invocation_logs: %Schema{
          type: :boolean,
          description: "Cloudflare adds one log record per request (default true)"
        }
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CloudflareDestinationsGuideOutput",
      type: :object,
      properties: %{
        destinations: %Schema{
          type: :array,
          description:
            "what to enter at Cloudflare for each destination, in the order of its form",
          items: %Schema{
            type: :object,
            properties: %{
              id: S.nstr("the destination (`cfd_...`); null when it is not created yet"),
              name: S.str("Destination name"),
              type: %Schema{
                type: :string,
                enum: ["Traces", "Logs"],
                description: "Destination type"
              },
              signal: S.signal("the signal"),
              endpoint: S.str("OTLP endpoint"),
              header_name: S.str("Custom header: name"),
              header_value:
                S.str(
                  "Custom header: value, with the key cut; create and rotate_key show it in full once"
                ),
              verified_at: S.nts("the first request that arrived; null = none yet")
            }
          }
        },
        wrangler_toml: S.str("the block for the worker's wrangler.toml"),
        wrangler_jsonc: S.str("the same for wrangler.jsonc"),
        dashboard_url: S.str("Cloudflare's destinations page"),
        token_url:
          S.str(
            "Cloudflare's API token page with Ket's permissions filled in, for cloudflare.connect"
          ),
        docs_url: S.str("Cloudflare's guide to the export"),
        pricing_url: S.str("Cloudflare's observability prices"),
        notes: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "what is wrong or still to do"
        }
      }
    })
  end

  use Ket.Op,
    name: "cloudflare_destinations.guide",
    summary: "Get the Cloudflare setup guide",
    description: """
    What to enter at Cloudflare so that Workers traces and logs reach this environment: for each destination the
    name, type, OTLP endpoint and Authorization header (the key is cut: only create and rotate_key show it), and the
    worker's Wrangler config in TOML and JSONC with the destination names filled in. persist, head_sampling_rate and
    invocation_logs set those options in the snippet. notes says what would stop the data: no destination yet, a
    public URL Cloudflare cannot reach, OTLP turned off, a revoked key.
    """,
    permission: "integrations:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/cloudflare/guide"},
    risk: :read,
    toolset: :integrations,
    examples: [
      %{
        input: %{env_id: S.ids().env_id, id: S.ids().id},
        output: %{
          destinations: [
            %{
              id: S.ids().id,
              name: "ket-production-traces",
              type: "Traces",
              signal: "traces",
              endpoint: "https://ket.example.com/otlp/v1/traces",
              header_name: "Authorization",
              header_value: "Bearer ket_sk_4fQ2x…",
              verified_at: nil
            }
          ],
          wrangler_toml: """
          [observability]
          enabled = true

          [observability.traces]
          enabled = true
          destinations = ["ket-production-traces"]
          head_sampling_rate = 1
          persist = false
          """,
          wrangler_jsonc: """
          {
            "observability": {
              "enabled": true,
              "traces": {
                "enabled": true,
                "destinations": ["ket-production-traces"],
                "head_sampling_rate": 1,
                "persist": false
              }
            }
          }
          """,
          dashboard_url: "https://dash.cloudflare.com/?to=/:account/observability/destinations",
          token_url: "https://dash.cloudflare.com/profile/api-tokens?name=Ket",
          docs_url:
            "https://developers.cloudflare.com/workers/observability/exporting-opentelemetry-data/",
          pricing_url: "https://developers.cloudflare.com/observability/pricing/",
          notes: [
            "Deploy the worker after the change. The first data can take several minutes to arrive."
          ]
        },
        note: "the values of one destination"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    t = opts[:target]

    with {:ok, rows} <- rows(t.env_id, input.id) do
      {:ok,
       Destinations.guide(t, rows,
         persist: input.persist,
         head_sampling_rate: input.head_sampling_rate,
         invocation_logs: input.invocation_logs
       )}
    end
  end

  defp rows(env_id, nil), do: {:ok, Destinations.newest(env_id)}
  defp rows(env_id, id), do: with({:ok, d} <- Destinations.get(env_id, id), do: {:ok, [d]})
end
