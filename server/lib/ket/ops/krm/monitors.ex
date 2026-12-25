defmodule Ket.Ops.Krm.MonitorsList do
  @moduledoc "Op `krm_monitors.list` (26 §9.1, §13)."
  alias Ket.Ops.Krm.Schemas
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "KrmMonitorsListInput",
      type: :object,
      properties:
        Map.merge(Page.search_input("name, description or hostname"), %{
          org_id: %Schema{type: :string, description: "Org id (`org_...`)"},
          env_id: %Schema{
            type: :string,
            description: "only this environment; omitted: every one the caller reads"
          },
          state: %Schema{
            type: :string,
            enum: ~w(pending online degraded offline disabled retired)
          },
          os: %Schema{type: :string, description: "linux, macos, windows or freebsd"},
          platform: %Schema{
            type: :string,
            enum: ["railway", "cloudflare"],
            description: "only monitors a platform feeds (no agent)"
          },
          group_key: %Schema{
            type: :string,
            description:
              "one platform group: `railway:<service id>` (a service and its replicas) or `cloudflare:<account id>`"
          },
          label: %Schema{type: :string, description: "`key` (has the label) or `key=value`"},
          profile_id: %Schema{type: :string, description: "monitors using this `krp_` profile"},
          hide_retired: %Schema{
            type: :boolean,
            description:
              "leave out retired platform replicas (the Nodes page default); ignored with state"
          }
        }),
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.MonitorView

    OpenApiSpex.schema(%{
      title: "KrmMonitorsListOutput",
      type: :object,
      properties: %{monitors: %Schema{type: :array, items: MonitorView}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "krm_monitors.list",
    summary: "List KRM monitors (hosts reporting metrics)",
    description: """
    Lists KetResourceMonitor monitors (one per host, container or VM running the KRM agent) by name, paged with
    limit/after. With env_id: that environment's; without: every environment of the org the caller may read.
    Filters: state (pending = never connected, online, degraded = collector errors, buffer drops, a rejected config
    or clock skew > 30 s, offline = silent past offline_after, disabled, retired = a platform replica that is gone),
    os, label (`key` or `key=value`), profile_id, platform (railway or
    cloudflare: monitors fed by it, no agent), group_key, q (name, description, hostname), hide_retired (leave out replicas that are gone). Railway rows carry
    platform_ref (service, replica id, region, deployment, Railway status; on Ket's replicas the Erlang node and
    roles) and group_key (a service and its replicas), Cloudflare rows the Worker or zone and its account. Each row has its agent version, update_available, config_version
    and applied_version. Live collector states and the inventory: krm_monitors.status.
    """,
    permission: "monitors:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/krm-monitors"},
    risk: :read,
    toolset: :monitors,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org_id, env_id: Schemas.ids().env_id, state: "online"},
        output: %{monitors: [Schemas.monitor_example()], next: nil},
        note: "the online monitors of an environment"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]
    env_ids = if target.env_id, do: [target.env_id], else: readable(actor, target.org_id)

    opts =
      Page.opts(input) ++
        [
          state: input.state,
          os: input.os,
          label: input.label,
          profile_id: input.profile_id,
          platform: input.platform,
          group_key: input.group_key,
          hide_retired: Map.get(input, :hide_retired) == true
        ]

    with {:ok, {rows, next}} <- Ket.Krm.list_monitors(env_ids, opts) do
      {:ok,
       %{
         monitors:
           Enum.map(rows, &Schemas.monitor(&1, Ket.Krm.update_available?(&1.agent_version))),
         next: next
       }}
    end
  end

  defp readable(actor, org_id) do
    for p <- Ket.Tenancy.list_projects(org_id),
        e <- Ket.Tenancy.list_environments(p.id),
        Ket.Authz.can?(actor, "monitors:read", %{org_id: org_id, project_id: p.id, env_id: e.id}),
        do: e.id
  end
end

defmodule Ket.Ops.Krm.MonitorsGet do
  @moduledoc "Op `krm_monitors.get` (26 §9.1)."
  alias Ket.Ops.Krm.{MonitorView, Schemas}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.Schemas
    OpenApiSpex.schema(Schemas.in_monitor("KrmMonitorsGetInput"))
  end

  use Ket.Op,
    name: "krm_monitors.get",
    summary: "Get a KRM monitor",
    description: """
    Reads one KRM monitor by `krm_` id or name: description, ordered profile_ids, labels, lock, enabled, state with
    its reason and time, last_seen_at, agent version (update_available when older than the KRM this Ket ships), OS,
    arch, hostname, machine_changed_at (another machine id reported with the same token), config_version and the
    applied_version the agent acked (config_error when it rejected one), buffer and drop totals, clock skew.
    """,
    permission: "monitors:read",
    scope: :environment,
    input: Input,
    output: MonitorView,
    http: {:get, "/api/v1/environments/:env_id/krm-monitors/:monitor"},
    risk: :read,
    toolset: :monitors,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id, monitor: "web-1"},
        output: Schemas.monitor_example(),
        note: "by name"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, m} <- Ket.Krm.get_monitor(opts[:target], input.monitor),
         do: {:ok, Schemas.monitor(Ket.Krm.status(m))}
  end
end

defmodule Ket.Ops.Krm.MonitorsStatus do
  @moduledoc "Op `krm_monitors.status` (26 §9.4)."
  alias Ket.Ops.Krm.{Schemas, StatusView}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.Schemas
    OpenApiSpex.schema(Schemas.in_monitor("KrmMonitorsStatusInput"))
  end

  use Ket.Op,
    name: "krm_monitors.status",
    summary: "Get a KRM monitor's live status and inventory",
    description: """
    The live view of one monitor (`krm_` id or name): everything krm_monitors.get returns plus collectors (name →
    state ok | slow | unavailable with reason | permission_denied with the grant to add | error with the last
    message), the collectors the agent can run (available), buffer (bytes, oldest batch age, drops, whether it is
    dropping now), the overrides report of its newest ack (krm.toml keys applied and ignored with the reason) and
    the inventory (CPUs, mounts, interfaces, containers, GPUs, detected runtimes, checks). last_seen_at includes
    this node's newest contact.
    """,
    permission: "monitors:read",
    scope: :environment,
    input: Input,
    output: StatusView,
    http: {:get, "/api/v1/environments/:env_id/krm-monitors/:monitor/status"},
    risk: :read,
    toolset: :monitors,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id, monitor: Schemas.ids().monitor_id},
        output: Schemas.status_example(),
        note: "a healthy monitor without temperature sensors"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, m} <- Ket.Krm.get_monitor(opts[:target], input.monitor),
         do: {:ok, Schemas.status(Ket.Krm.status(m))}
  end
end

defmodule Ket.Ops.Krm.MonitorFields do
  @moduledoc false
  # the writable monitor fields of krm_monitors.create and krm_monitors.update
  alias Ket.Ops.Krm.Schemas, as: S
  alias OpenApiSpex.Schema

  def props do
    %{
      description: %Schema{type: :string, maxLength: 2000, nullable: true},
      profile_ids: %Schema{
        type: :array,
        items: %Schema{type: :string},
        maxItems: 50,
        description: "`krp_` profiles in order; a later profile wins over an earlier one"
      },
      labels: S.labels(),
      lock: S.lock(),
      offline_after_s: %Schema{
        type: :integer,
        minimum: 30,
        maximum: 86_400,
        nullable: true,
        description:
          "seconds without contact before offline; null = the env's, else 3 × flush (≥ 60)"
      },
      transport_hint: %Schema{
        type: :string,
        nullable: true,
        description:
          "how the agent sends: native (default) or otlp; informational, the config decides"
      }
    }
  end

  @doc false
  def attrs(input, opts) do
    input
    |> Ket.Op.params()
    |> Map.merge(Ket.Op.nulls(opts, [:description, :offline_after_s, :transport_hint]))
    |> Map.drop([:env_id, :monitor])
  end
end

defmodule Ket.Ops.Krm.MonitorsCreate do
  @moduledoc "Op `krm_monitors.create` (26 §9.1)."
  alias Ket.Ops.Krm.{MonitorFields, MonitorView, Schemas, VaultRefs}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.{MonitorFields, Schemas}

    OpenApiSpex.schema(
      Schemas.input(
        "KrmMonitorsCreateInput",
        Map.put(MonitorFields.props(), :name, %Schema{
          type: :string,
          description: "unique per environment: [a-z0-9][a-z0-9._-]{0,62} (the krm.toml `name`)"
        }),
        [:name]
      )
    )
  end

  use Ket.Op,
    name: "krm_monitors.create",
    summary: "Create a KRM monitor",
    description: """
    Creates a KRM monitor (state pending until its agent first connects) with its first config version: name
    (unique per env, [a-z0-9][a-z0-9._-]{0,62}), description, profile_ids (ordered, later wins; see
    krm_profiles.list), labels (static labels on every series), lock ("none", "all" or key paths the agent's
    krm.toml overrides may not change) and offline_after_s. The config resolves as defaults < env settings <
    profiles < the monitor's own overrides (krm_config.update). Then krm_monitors.install_commands gives the
    install command (with a token when minted there), or use an enrollment key (krm_enrollment.create).
    """,
    permission: "monitors:write",
    scope: :environment,
    input: Input,
    output: MonitorView,
    http: {:post, "/api/v1/environments/:env_id/krm-monitors"},
    risk: :write,
    toolset: :monitors,
    examples: [
      %{
        input: %{
          env_id: Schemas.ids().env_id,
          name: "web-1",
          profile_ids: [Schemas.ids().profile_id],
          labels: %{"dc" => "fra1", "role" => "web"}
        },
        output:
          Schemas.monitor_example(%{
            state: "pending",
            state_reason: nil,
            state_changed_at: nil,
            last_seen_at: nil,
            agent_version: nil,
            protocol: nil,
            os: nil,
            arch: nil,
            hostname: nil,
            config_version: 1,
            applied_version: nil,
            clock_skew_ms: nil
          }),
        note: "a web node using one profile"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    seen = VaultRefs.seen(opts[:target], [])

    with {:ok, m} <-
           Ket.Krm.create_monitor(opts[:target], MonitorFields.attrs(input, opts), actor.id),
         :ok <- VaultRefs.allowed(actor, opts[:target], [m.id], seen),
         do: {:ok, Schemas.monitor(m)}
  end
end

defmodule Ket.Ops.Krm.MonitorsUpdate do
  @moduledoc "Op `krm_monitors.update` (26 §9.1)."
  alias Ket.Ops.Krm.{MonitorFields, MonitorView, Schemas, VaultRefs}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.{MonitorFields, Schemas}

    OpenApiSpex.schema(
      Schemas.in_monitor(
        "KrmMonitorsUpdateInput",
        Map.put(MonitorFields.props(), :name, %Schema{
          type: :string,
          description: "a new name (the agent's krm.toml must follow)"
        })
      )
    )
  end

  use Ket.Op,
    name: "krm_monitors.update",
    summary: "Change a KRM monitor",
    description: """
    Changes a KRM monitor (`krm_` id or name); omitted fields are kept, null clears description, offline_after_s
    and transport_hint. profile_ids replaces the ordered list (later wins), labels replaces the monitor's own
    labels, lock sets which keys ignore the agent's krm.toml overrides. When the resolved config changes, a new
    config version is pushed and the agent's long poll wakes within about a second on any node.
    """,
    permission: "monitors:write",
    scope: :environment,
    input: Input,
    output: MonitorView,
    http: {:patch, "/api/v1/environments/:env_id/krm-monitors/:monitor"},
    risk: :write,
    toolset: :monitors,
    idempotent: true,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id, monitor: "web-1", lock: ["retention", "transport"]},
        output: Schemas.monitor_example(%{lock: ["retention", "transport"], config_version: 4}),
        note: "lock retention and transport against local overrides"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, m} <- Ket.Krm.get_monitor(opts[:target], input.monitor),
         seen = VaultRefs.seen(opts[:target], [m.id]),
         {:ok, m} <- Ket.Krm.update_monitor(m, MonitorFields.attrs(input, opts), actor.id),
         :ok <- VaultRefs.allowed(actor, opts[:target], [m.id], seen),
         do: {:ok, Schemas.monitor(Ket.Krm.status(m))}
  end
end

defmodule Ket.Ops.Krm.MonitorsDelete do
  @moduledoc "Op `krm_monitors.delete` (26 §9.1)."
  alias Ket.Ops.Krm.{MonitorView, Schemas}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.Schemas
    OpenApiSpex.schema(Schemas.in_monitor("KrmMonitorsDeleteInput"))
  end

  use Ket.Op,
    name: "krm_monitors.delete",
    summary: "Delete a KRM monitor",
    description: """
    Deletes a KRM monitor (`krm_` id or name) with its config history and revokes all its tokens on every node at
    once; its agent is refused from then on. Stored metrics stay until their retention ends. To stop a monitor
    without losing it, use krm_monitors.disable.
    """,
    permission: "monitors:delete",
    scope: :environment,
    input: Input,
    output: MonitorView,
    http: {:delete, "/api/v1/environments/:env_id/krm-monitors/:monitor"},
    risk: :destructive,
    toolset: :monitors,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id, monitor: "web-1"},
        output: Schemas.monitor_example(),
        note: "a decommissioned host"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, m} <- Ket.Krm.get_monitor(opts[:target], input.monitor),
         {:ok, m} <- Ket.Krm.delete_monitor(m),
         do: {:ok, Schemas.monitor(m), %{name: [m.name, nil]}}
  end
end

defmodule Ket.Ops.Krm.MonitorsEnable do
  @moduledoc "Op `krm_monitors.enable` (26 §9.1)."
  alias Ket.Ops.Krm.{MonitorsDisable, MonitorView, Schemas}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.Schemas
    OpenApiSpex.schema(Schemas.in_monitor("KrmMonitorsEnableInput"))
  end

  use Ket.Op,
    name: "krm_monitors.enable",
    summary: "Enable a KRM monitor",
    description: """
    Re-enables a disabled KRM monitor (`krm_` id or name): its agent is accepted again; the state goes to offline
    (pending if it never connected) until the next contact.
    """,
    permission: "monitors:write",
    scope: :environment,
    input: Input,
    output: MonitorView,
    http: {:post, "/api/v1/environments/:env_id/krm-monitors/:monitor/enable"},
    risk: :write,
    toolset: :monitors,
    idempotent: true,
    undo: {:inverse, "krm_monitors.disable"},
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id, monitor: "web-1"},
        output: Schemas.monitor_example(%{state: "offline", state_reason: "enabled"}),
        note: "back after maintenance"
      }
    ]

  @impl true
  def run(_actor, input, opts), do: MonitorsDisable.toggle(input, opts, true)
end

defmodule Ket.Ops.Krm.MonitorsDisable do
  @moduledoc "Op `krm_monitors.disable` (26 §9.1)."
  alias Ket.Ops.Krm.{MonitorView, Schemas}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.Schemas
    OpenApiSpex.schema(Schemas.in_monitor("KrmMonitorsDisableInput"))
  end

  use Ket.Op,
    name: "krm_monitors.disable",
    summary: "Disable a KRM monitor",
    description: """
    Disables a KRM monitor (`krm_` id or name): state disabled, its agent's requests are refused (403) until
    krm_monitors.enable; its tokens, config and stored metrics stay.
    """,
    permission: "monitors:write",
    scope: :environment,
    input: Input,
    output: MonitorView,
    http: {:post, "/api/v1/environments/:env_id/krm-monitors/:monitor/disable"},
    risk: :write,
    toolset: :monitors,
    idempotent: true,
    undo: {:inverse, "krm_monitors.enable"},
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id, monitor: "web-1"},
        output:
          Schemas.monitor_example(%{
            enabled: false,
            state: "disabled",
            state_reason: "disabled by an admin"
          }),
        note: "pause a host"
      }
    ]

  @impl true
  def run(_actor, input, opts), do: toggle(input, opts, false)

  @doc false
  def toggle(input, opts, enabled) do
    with {:ok, m} <- Ket.Krm.get_monitor(opts[:target], input.monitor),
         {:ok, m} <- Ket.Krm.set_enabled(m, enabled),
         do: {:ok, Schemas.monitor(m), %{enabled: [not enabled, enabled]}}
  end
end

defmodule Ket.Ops.Krm.MonitorsInstallCommands do
  @moduledoc "Op `krm_monitors.install_commands` (26 §13.1)."
  alias Ket.Krm.Install
  alias Ket.Ops.Krm.{Schemas, VaultRefs}
  alias Ket.Ops.Proposals
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.Schemas

    OpenApiSpex.schema(
      Schemas.in_monitor("KrmMonitorsInstallCommandsInput", %{
        os: %Schema{type: :string, enum: ~w(linux macos windows freebsd)},
        arch: %Schema{type: :string, enum: ~w(x86_64 aarch64)},
        method: %Schema{type: :string, enum: ~w(service docker helm manual)},
        mint_token: %Schema{
          type: :boolean,
          description:
            "mint a new monitor token and embed it once (monitors:admin; older tokens keep their grace)"
        },
        endpoint: %Schema{
          type: :string,
          description: "the Ket URL agents reach; default this Ket's public URL"
        }
      })
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.TokenView

    OpenApiSpex.schema(%{
      title: "KrmMonitorsInstallCommandsOutput",
      type: :object,
      properties: %{
        commands: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              method: %Schema{type: :string, enum: ~w(service docker helm manual)},
              os: %Schema{type: :string, nullable: true},
              arch: %Schema{type: :string, nullable: true},
              command: %Schema{
                type: :string,
                description: "copyable; `<TOKEN>` unless a token was minted"
              },
              note: %Schema{
                type: :string,
                nullable: true,
                description:
                  "what the command still needs, e.g. this Ket has no binary for that system"
              }
            }
          }
        },
        token: %Schema{type: :string, nullable: true, description: "the minted token, shown once"},
        token_key: %Schema{
          allOf: [TokenView],
          nullable: true,
          description: "the minted token's metadata"
        }
      }
    })
  end

  use Ket.Op,
    name: "krm_monitors.install_commands",
    summary: "Get the install commands of a KRM monitor",
    description: """
    Copyable commands that install the KRM agent for one monitor (`krm_` id or name): a service install per
    platform (linux, macos, freebsd on x86_64/aarch64 with curl + sha256 check + `krm service install`; windows in
    elevated PowerShell), the docker one-liner, Helm values and a manual krm.toml. Narrow with os, arch, method.
    `note` says what a command still needs, e.g. when this Ket has no binary for that system (krm_downloads.list).
    The token shows as `<TOKEN>`; mint_token: true (monitors:admin, humans only) mints a new monitor token, embeds
    it and returns it once. endpoint defaults to this Ket's public URL.
    """,
    permission: "monitors:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/krm-monitors/:monitor/install-commands"},
    risk: :write,
    toolset: :monitors,
    secret_output: true,
    sensitive_inputs: [:mint_token],
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id, monitor: "web-1", method: "docker"},
        output: %{
          commands: [
            %{
              method: "docker",
              os: "linux",
              arch: nil,
              command:
                "docker run -d --name ket-krm --restart unless-stopped -e KRM_NAME=web-1 " <>
                  "-e KRM_ENDPOINT=https://ket.example.com -e KRM_TOKEN=<TOKEN> ghcr.io/acme/ket-krm:1.4.0",
              note: nil
            }
          ],
          token: nil,
          token_key: nil
        },
        note: "the docker one-liner without a token"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]

    with {:ok, m} <- Ket.Krm.get_monitor(target, input.monitor),
         {:ok, token, key} <- mint(actor, m, input, target) do
      commands =
        Install.commands(m,
          endpoint: input.endpoint || base(),
          token: token,
          os: input.os,
          arch: input.arch,
          method: input.method
        )

      out = %{commands: commands, token: token, token_key: key && Schemas.token(key)}
      if key, do: {:ok, out, %{token: [nil, key.id]}}, else: {:ok, out, :unchanged}
    end
  end

  defp mint(actor, m, %{mint_token: true}, target) do
    if Ket.Authz.can?(actor, "monitors:admin", target) do
      with :ok <- VaultRefs.token_allowed(actor, target, Ket.Krm.token_secrets(m, %{})),
           do: Ket.Krm.mint_token(m, %{}, actor.id)
    else
      {:error, Ket.Error.new(:forbidden, "minting a monitor token needs monitors:admin")}
    end
  end

  defp mint(_actor, _m, _input, _target), do: {:ok, nil, nil}

  defp base do
    case Proposals.public_base() do
      "" -> "https://ket.example.com"
      url -> url
    end
  end
end

defmodule Ket.Ops.Krm.MonitorsTokens do
  @moduledoc "Op `krm_monitors.tokens` (26 §9.2)."
  alias Ket.Ops.Krm.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.Schemas
    OpenApiSpex.schema(Schemas.in_monitor("KrmMonitorsTokensInput"))
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.TokenView

    OpenApiSpex.schema(%{
      title: "KrmMonitorsTokensOutput",
      type: :object,
      properties: %{tokens: %Schema{type: :array, items: TokenView}}
    })
  end

  use Ket.Op,
    name: "krm_monitors.tokens",
    summary: "List a KRM monitor's tokens",
    description: """
    The live `ket_krm_` tokens of one monitor (`krm_` id or name), newest first: name, display prefix, scopes
    (ingest, logs, config, otlp), ip_allow, expiry (a rotated token expires at the end of its grace), last use and
    IP. Never the token itself.
    """,
    permission: "monitors:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/krm-monitors/:monitor/tokens"},
    risk: :read,
    toolset: :monitors,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id, monitor: "web-1"},
        output: %{tokens: [Schemas.token_example()]},
        note: "one live token"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, m} <- Ket.Krm.get_monitor(opts[:target], input.monitor),
         do: {:ok, %{tokens: Enum.map(Ket.Krm.tokens(m), &Schemas.token/1)}}
  end
end

defmodule Ket.Ops.Krm.MonitorsRotateToken do
  @moduledoc "Op `krm_monitors.rotate_token` (26 §9.2)."
  alias Ket.Ops.Krm.{Schemas, VaultRefs}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.Schemas

    OpenApiSpex.schema(
      Schemas.in_monitor("KrmMonitorsRotateTokenInput", %{
        grace_s: %Schema{
          type: :integer,
          minimum: 0,
          maximum: 2_592_000,
          description: "seconds the older tokens keep working (default 86400)"
        },
        name: %Schema{type: :string, maxLength: 200, description: "first token only"},
        scopes: %Schema{
          type: :array,
          items: %Schema{type: :string, enum: ~w(ingest logs config otlp)},
          minItems: 1,
          description: "first token only (default all four); a rotation keeps the newest token's"
        },
        ip_allow: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "first token only: CIDRs"
        },
        expires_at: %Schema{type: :string, format: :"date-time", description: "first token only"}
      })
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.TokenView

    OpenApiSpex.schema(%{
      title: "KrmMonitorsRotateTokenOutput",
      type: :object,
      properties: %{
        token: %Schema{type: :string, description: "the new `ket_krm_` token, shown once"},
        key: TokenView
      }
    })
  end

  use Ket.Op,
    name: "krm_monitors.rotate_token",
    summary: "Rotate a KRM monitor's token",
    description: """
    Mints a new `ket_krm_` token for one monitor (`krm_` id or name) with the settings of its newest token and
    returns it once; every older live token keeps working for grace_s (default 24 h), then expires. A monitor
    without a token gets its first one (name, scopes, ip_allow, expires_at apply then). Put the new token in the
    agent's token_file and restart it. Humans only.
    """,
    permission: "monitors:admin",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/krm-monitors/:monitor/tokens/rotate"},
    risk: :write,
    toolset: :monitors,
    exposure: [:rest],
    secret_output: true,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id, monitor: "web-1", grace_s: 3600},
        output: %{token: "ket_krm_8fQ2xY7…", key: Schemas.token_example()},
        note: "rotate with one hour of grace"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    attrs = Map.take(Ket.Op.params(input), [:name, :scopes, :ip_allow, :expires_at])

    with {:ok, m} <- Ket.Krm.get_monitor(opts[:target], input.monitor),
         scopes = rotated_scopes(m, attrs),
         :ok <- VaultRefs.token_allowed(actor, opts[:target], Ket.Krm.token_secrets(m, scopes)),
         {:ok, token, key} <- Ket.Krm.rotate_token(m, input.grace_s || 86_400, attrs, actor.id) do
      {:ok, %{token: token, key: Schemas.token(key)}, %{token: [nil, key.id]}}
    else
      {:error, :not_live} -> {:error, Ket.Error.new(:conflict, "the token was revoked meanwhile")}
      error -> error
    end
  end

  # a rotation keeps the newest token's scopes, `scopes` counts for a first token only
  defp rotated_scopes(m, attrs) do
    case Ket.Krm.tokens(m) do
      [newest | _] -> %{scopes: newest.scopes}
      [] -> attrs
    end
  end
end

defmodule Ket.Ops.Krm.MonitorsRevokeToken do
  @moduledoc "Op `krm_monitors.revoke_token` (26 §9.2)."
  alias Ket.Ops.Krm.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.Schemas

    OpenApiSpex.schema(
      Schemas.in_monitor("KrmMonitorsRevokeTokenInput", %{
        key_id: %Schema{
          type: :string,
          description: "the `key_` id of one token; omitted: all of them"
        }
      })
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "KrmMonitorsRevokeTokenOutput",
      type: :object,
      properties: %{revoked: %Schema{type: :array, items: %Schema{type: :string}}}
    })
  end

  use Ket.Op,
    name: "krm_monitors.revoke_token",
    summary: "Revoke a KRM monitor's tokens",
    description: """
    Revokes one token (key_id) or every token of a monitor (`krm_` id or name) on every node at once: the agent's
    next request answers 401. The monitor and its data stay; rotate_token or install_commands mint a new token.
    """,
    permission: "monitors:admin",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/krm-monitors/:monitor/tokens/revoke"},
    risk: :destructive,
    toolset: :monitors,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id, monitor: "web-1", key_id: Schemas.ids().key_id},
        output: %{revoked: [Schemas.ids().key_id]},
        note: "a leaked token"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, m} <- Ket.Krm.get_monitor(opts[:target], input.monitor),
         {:ok, ids} <- Ket.Krm.revoke_tokens(m, input.key_id),
         do: {:ok, %{revoked: ids}, %{revoked: [nil, ids]}}
  end
end
