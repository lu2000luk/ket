defmodule Ket.Ops.Krm.SelfView do
  @moduledoc false
  # the shared views of the self-monitor and instance KRM Ops (26 §10, §13)
  alias Ket.Krm.Local
  alias Ket.Krm.Self, as: Settings
  alias Ket.Ops.Krm.Schemas
  alias OpenApiSpex.Schema

  @ids Schemas.ids()

  @doc false
  def org,
    do: %{
      org_id: %Schema{type: :string, description: "Org id (`org_...`) the call is audited under"}
    }

  @doc false
  def node_schema,
    do: %Schema{
      type: :object,
      properties: %{
        node: %Schema{type: :string, description: "the Erlang node"},
        hostname: %Schema{type: :string},
        enabled: %Schema{type: :boolean, description: "the self-monitor should run on this node"},
        state: %Schema{
          type: :string,
          enum: ~w(off running backoff crashed no_binary error unreachable),
          description:
            "crashed: five exits in 10 minutes, restarts stopped until enabled again; no_binary: KET_KRM_BIN is " <>
              "missing (Ket's internals are still reported)"
        },
        reason: %Schema{type: :string, nullable: true},
        monitor_id: %Schema{type: :string, nullable: true},
        monitor: %Schema{type: :string, nullable: true, description: "`ket@<hostname>`"},
        env_id: %Schema{type: :string, nullable: true},
        os_pid: %Schema{type: :integer, nullable: true},
        restarts: %Schema{type: :integer},
        supervisor: %Schema{type: :string, enum: ~w(muontrap port)},
        binary: %Schema{type: :string},
        socket: %Schema{type: :string, nullable: true},
        reported_at: %Schema{
          type: :string,
          format: :"date-time",
          nullable: true,
          description: "the last self-report of Ket's internals"
        }
      },
      required: [:node, :state]
    }

  @doc false
  def self_schema(title),
    do: %Schema{
      title: title,
      type: :object,
      properties: %{
        enabled: %Schema{type: :boolean, description: "on for every node (a node override wins)"},
        env_id: %Schema{type: :string, nullable: true, description: "the chosen environment"},
        effective_env_id: %Schema{
          type: :string,
          nullable: true,
          description:
            "where the self-monitors write: env_id, else the first production environment"
        },
        node_overrides: %Schema{
          type: :object,
          additionalProperties: %Schema{type: :boolean},
          description: "per-node on/off by Erlang node name"
        },
        public_downloads: %Schema{type: :boolean},
        nodes: %Schema{type: :array, items: node_schema()}
      },
      required: [:enabled, :nodes]
    }

  @doc false
  def node_example,
    do: %{
      node: "ket@10.0.0.4",
      hostname: "web-1",
      enabled: true,
      state: "running",
      reason: nil,
      monitor_id: @ids.monitor_id,
      monitor: "ket@web-1",
      env_id: @ids.env_id,
      os_pid: 4242,
      restarts: 0,
      supervisor: "muontrap",
      binary: "/opt/ket/krm/krm",
      socket: "/var/lib/ket/krm/krm.sock",
      reported_at: "2026-12-09T10:00:00Z"
    }

  @doc false
  def self_example(enabled \\ true),
    do: %{
      enabled: enabled,
      env_id: nil,
      effective_env_id: @ids.env_id,
      node_overrides: %{},
      public_downloads: true,
      nodes: [
        if(enabled,
          do: node_example(),
          else: %{node_example() | enabled: false, state: "off", os_pid: nil, socket: nil}
        )
      ]
    }

  @doc false
  def view(settings), do: Settings.view(settings)

  @doc false
  def instance_view(settings) do
    boot = Application.get_env(:ket, :boot, [])

    %{
      public_downloads: settings["public_downloads"],
      self_env_id: settings["self"]["env_id"],
      krm_bin: boot[:krm_bin] || "/opt/ket/krm/krm",
      krm_socket:
        boot[:krm_socket] || Path.join(boot[:data_dir] || "/var/lib/ket", "krm/krm.sock")
    }
  end

  @doc false
  # an environment of the actor's org (or nil)
  def env_ok(nil, _org_id), do: :ok

  def env_ok(env_id, org_id) do
    with %{} = env <- Ket.Tenancy.get_environment(env_id),
         %{org_id: ^org_id} <- Ket.Tenancy.get_project(env.project_id) do
      :ok
    else
      _ -> {:error, Ket.Error.new(:not_found, "no environment #{env_id} in this org")}
    end
  end

  @doc false
  # a node running the self-monitor process
  def node_ok(nil), do: :ok

  def node_ok(name) do
    if name in Local.nodes(),
      do: :ok,
      else: {:error, Ket.Error.new(:not_found, "no api node #{name} in the cluster")}
  end

  @doc false
  # stores the change, applies it on every node (outside the Op's transaction when prepare/3 ran) and answers
  def change(changes, reset) do
    with {:ok, settings, diff} <- Settings.update(changes) do
      Local.apply_all(reset: reset)
      {:ok, settings, diff}
    end
  end
end

defmodule Ket.Ops.Krm.SelfGet do
  @moduledoc "Op `krm_self.get` (26 §10, §13): the self-monitor of every Ket node."
  alias Ket.Krm.Self, as: Settings
  alias Ket.Ops.Krm.SelfView

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "KrmSelfGetInput",
      type: :object,
      properties: SelfView.org(),
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(SelfView.self_schema("KrmSelfOutput"))
  end

  use Ket.Op,
    name: "krm_self.get",
    summary: "The KRM self-monitor of each Ket node",
    description: """
    "Install KRM on this node": whether the self-monitor is on (for every node, with per-node overrides), the
    environment its monitors write into (env_id, else the first production environment), and per Ket node with the
    api role its state: off, running, backoff (restarting after an exit), crashed (five exits in 10 minutes;
    restarts stopped until enabled again), no_binary (KET_KRM_BIN missing; Ket's internals are still reported),
    error; with the monitor ket@<hostname>, KRM's OS pid, restarts, the local socket and the last self-report.
    Needs instance admin.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/admin/krm/self"},
    risk: :read,
    exposure: [:rest, :mcp],
    toolset: :monitors,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q"},
        output: SelfView.self_example(),
        note: "running on one node"
      }
    ]

  @impl true
  def run(_actor, _input, _opts), do: {:ok, SelfView.view(Settings.settings())}
end

defmodule Ket.Ops.Krm.SelfEnable do
  @moduledoc "Op `krm_self.enable` (26 §10.1): turns the self-monitor on for every node or one."
  alias Ket.Krm.Self, as: Settings
  alias Ket.Ops.Krm.SelfView
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Krm.Self, as: Settings
    alias Ket.Ops.Krm.SelfView

    OpenApiSpex.schema(%{
      title: "KrmSelfEnableInput",
      type: :object,
      properties:
        Map.merge(SelfView.org(), %{
          env_id: %Schema{
            type: :string,
            description:
              "the environment the self-monitors write into (default: the one chosen before, else the first " <>
                "production environment)"
          },
          node: %Schema{
            type: :string,
            description: "only this Ket node (its Erlang node name); omitted: every node"
          }
        }),
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(SelfView.self_schema("KrmSelfEnableOutput"))
  end

  use Ket.Op,
    name: "krm_self.enable",
    summary: "Install KRM on this node",
    description: """
    Turns on the self-monitor: each Ket node with the api role creates (or adopts) its monitor ket@<hostname> with
    the ket-self profile in env_id (else the environment chosen before, else the first production environment),
    serves the KRM agent API on its local Unix socket (no network, no token) and runs the bundled KRM
    (KET_KRM_BIN) under supervision, restarting it with backoff. Ket's own internals (BEAM, Ket, app DB, analytics
    backend, workerd) are written under the same monitor every 10 s. With node, only that node changes; without,
    every node (per-node overrides cleared). Also restarts a self-monitor stopped after five exits. Answers every
    node's state. Needs instance admin; audited.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/admin/krm/self/enable"},
    risk: :write,
    exposure: [:rest, :mcp],
    toolset: :monitors,
    idempotent: true,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q"},
        output: SelfView.self_example(),
        note: "every node, into the first production environment"
      }
    ]

  @impl true
  def prepare(actor, input, opts) do
    with {:ok, settings, diff} <- change(actor, input),
         do: {:ok, Keyword.merge(opts, settings: settings, diff: diff)}
  end

  @impl true
  def run(actor, input, opts) do
    with {:ok, settings, diff} <- prepared(opts, fn -> change(actor, input) end),
         do: {:ok, SelfView.view(settings), diff}
  end

  defp change(actor, input) do
    p = Ket.Op.params(input)
    self = Settings.settings()["self"]

    with :ok <- SelfView.env_ok(p[:env_id], actor.org_id),
         :ok <- SelfView.node_ok(p[:node]) do
      change =
        case p[:node] do
          nil -> %{"enabled" => true, "nodes" => %{}}
          node -> %{"nodes" => Map.put(self["nodes"] || %{}, node, true)}
        end

      change = if p[:env_id], do: Map.put(change, "env_id", p[:env_id]), else: change
      SelfView.change(%{"self" => change}, true)
    end
  end

  @doc false
  def prepared(opts, fun) do
    case opts[:settings] do
      nil -> fun.()
      settings -> {:ok, settings, opts[:diff]}
    end
  end
end

defmodule Ket.Ops.Krm.SelfDisable do
  @moduledoc "Op `krm_self.disable` (26 §10.1): turns the self-monitor off for every node or one."
  alias Ket.Krm.Self, as: Settings
  alias Ket.Ops.Krm.{SelfEnable, SelfView}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Krm.Self, as: Settings
    alias Ket.Ops.Krm.SelfView

    OpenApiSpex.schema(%{
      title: "KrmSelfDisableInput",
      type: :object,
      properties:
        Map.put(SelfView.org(), :node, %Schema{
          type: :string,
          description: "only this Ket node (its Erlang node name); omitted: every node"
        }),
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(SelfView.self_schema("KrmSelfDisableOutput"))
  end

  use Ket.Op,
    name: "krm_self.disable",
    summary: "Stop KRM on this node",
    description: """
    Turns off the self-monitor: the node stops its KRM process and its local socket and disables its monitor
    ket@<hostname>. The monitor, its stored metrics and its config stay (the config stays editable); enable again to
    resume. With node, only that node changes; without, every node (per-node overrides cleared). Answers every
    node's state. Needs instance admin; audited.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/admin/krm/self/disable"},
    risk: :write,
    exposure: [:rest, :mcp],
    toolset: :monitors,
    idempotent: true,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q"},
        output: SelfView.self_example(false),
        note: "every node"
      }
    ]

  @impl true
  def prepare(_actor, input, opts) do
    with {:ok, settings, diff} <- change(input),
         do: {:ok, Keyword.merge(opts, settings: settings, diff: diff)}
  end

  @impl true
  def run(_actor, input, opts) do
    with {:ok, settings, diff} <- SelfEnable.prepared(opts, fn -> change(input) end),
         do: {:ok, SelfView.view(settings), diff}
  end

  defp change(input) do
    p = Ket.Op.params(input)
    self = Settings.settings()["self"]

    with :ok <- SelfView.node_ok(p[:node]) do
      change =
        case p[:node] do
          nil -> %{"enabled" => false, "nodes" => %{}}
          node -> %{"nodes" => Map.put(self["nodes"] || %{}, node, false)}
        end

      SelfView.change(%{"self" => change}, false)
    end
  end
end

defmodule Ket.Ops.Krm.InstanceSettingsGet do
  @moduledoc "Op `krm_instance_settings.get` (26 §13): the instance KRM settings."
  alias Ket.Krm.Self, as: Settings
  alias Ket.Ops.Krm.SelfView
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Krm.Self, as: Settings
    alias Ket.Ops.Krm.SelfView

    OpenApiSpex.schema(%{
      title: "KrmInstanceSettingsGetInput",
      type: :object,
      properties: SelfView.org(),
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "KrmInstanceSettingsOutput",
      type: :object,
      properties: %{
        public_downloads: %Schema{
          type: :boolean,
          description: "KRM binaries download without a key (rate limited per IP)"
        },
        self_env_id: %Schema{
          type: :string,
          nullable: true,
          description: "the self-monitors' environment (null: the first production environment)"
        },
        krm_bin: %Schema{type: :string, description: "KET_KRM_BIN"},
        krm_socket: %Schema{type: :string, description: "KET_KRM_SOCKET"}
      },
      required: [:public_downloads, :self_env_id, :krm_bin, :krm_socket]
    })
  end

  @example %{
    public_downloads: true,
    self_env_id: nil,
    krm_bin: "/opt/ket/krm/krm",
    krm_socket: "/var/lib/ket/krm/krm.sock"
  }

  @doc false
  def example, do: @example

  use Ket.Op,
    name: "krm_instance_settings.get",
    summary: "Instance KRM settings",
    description: """
    The instance-wide KRM settings: public_downloads (KRM binaries served by this Ket download without a key, rate
    limited per IP), self_env_id (the environment of the self-monitors; null means the first production
    environment), and the KRM binary (KET_KRM_BIN) and local socket (KET_KRM_SOCKET) of the self-monitor. Needs
    instance admin.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/admin/krm"},
    risk: :read,
    exposure: [:rest, :mcp],
    toolset: :monitors,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q"},
        output: @example,
        note: "the defaults"
      }
    ]

  @impl true
  def run(_actor, _input, _opts), do: {:ok, SelfView.instance_view(Settings.settings())}
end

defmodule Ket.Ops.Krm.InstanceSettingsUpdate do
  @moduledoc "Op `krm_instance_settings.update` (26 §13): changes the instance KRM settings."
  alias Ket.Ops.Krm.{InstanceSettingsGet, SelfEnable, SelfView}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Krm.Self, as: Settings
    alias Ket.Ops.Krm.SelfView

    OpenApiSpex.schema(%{
      title: "KrmInstanceSettingsUpdateInput",
      type: :object,
      properties:
        Map.merge(SelfView.org(), %{
          public_downloads: %Schema{type: :boolean},
          self_env_id: %Schema{
            type: :string,
            nullable: true,
            description: "null: the first production environment"
          }
        }),
      required: [:org_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "krm_instance_settings.update",
    summary: "Change the instance KRM settings",
    description: """
    Changes the instance-wide KRM settings: public_downloads (KRM binaries download without a key, rate limited
    per IP) and self_env_id (the environment of the self-monitors; null clears it back to the first production
    environment). A new environment moves every running self-monitor there at once: each node disables its old
    monitor and creates or adopts ket@<hostname> in the new one. Omitted fields stay. Needs instance admin; audited.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: InstanceSettingsGet.Output,
    http: {:patch, "/api/v1/orgs/:org_id/admin/krm"},
    risk: :write,
    exposure: [:rest, :mcp],
    toolset: :monitors,
    idempotent: true,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q", public_downloads: false},
        output: %{InstanceSettingsGet.example() | public_downloads: false},
        note: "downloads need a key"
      }
    ]

  @impl true
  def prepare(actor, input, opts) do
    with {:ok, settings, diff} <- change(actor, input, opts),
         do: {:ok, Keyword.merge(opts, settings: settings, diff: diff)}
  end

  @impl true
  def run(actor, input, opts) do
    with {:ok, settings, diff} <- SelfEnable.prepared(opts, fn -> change(actor, input, opts) end),
         do: {:ok, SelfView.instance_view(settings), diff}
  end

  defp change(actor, input, opts) do
    p = input |> Ket.Op.params() |> Map.merge(Ket.Op.nulls(opts, [:self_env_id]))

    with :ok <- SelfView.env_ok(p[:self_env_id], actor.org_id) do
      downloads = Map.new(Map.take(p, [:public_downloads]), fn {k, v} -> {to_string(k), v} end)

      self =
        if Map.has_key?(p, :self_env_id),
          do: %{"self" => %{"env_id" => p.self_env_id}},
          else: %{}

      changes = Map.merge(downloads, self)

      SelfView.change(changes, false)
    end
  end
end

defmodule Ket.Ops.Krm.DownloadsList do
  @moduledoc "Op `krm_downloads.list` (26 §11.4)."
  alias Ket.Krm.Downloads
  alias Ket.Ops.Krm.Schemas
  alias Ket.Ops.Proposals
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.Schemas
    OpenApiSpex.schema(Schemas.input("KrmDownloadsListInput", %{}))
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "KrmDownloadsListOutput",
      type: :object,
      properties: %{
        public: %Schema{type: :boolean, description: "whether a download needs no key"},
        downloads: %Schema{
          type: :array,
          description: "one entry per binary, empty when this Ket has none",
          items: %Schema{
            type: :object,
            properties: %{
              os: %Schema{type: :string, description: "linux, macos, windows or freebsd"},
              arch: %Schema{type: :string, description: "ends in -gpu for the NVIDIA builds"},
              version: %Schema{
                type: :string,
                nullable: true,
                description: "null when the folder has no SHA256SUMS"
              },
              size: %Schema{type: :integer, description: "bytes"},
              sha256: %Schema{
                type: :string,
                description: "SHA-256 checksum of the binary, in hex"
              },
              url: %Schema{type: :string, description: "the binary; its checksum is at …/sha256"}
            }
          }
        }
      },
      required: [:public, :downloads]
    })
  end

  use Ket.Op,
    name: "krm_downloads.list",
    summary: "List the KRM binaries this Ket serves",
    description: """
    The KRM binaries in KET_KRM_DIST_DIR (at most nine: linux, macos, windows and freebsd, and the linux GPU builds):
    version, size, SHA-256 and download URL. Empty when the Ket image was built without KRM. A download needs no key
    while `public` is true (krm_instance_settings.update); otherwise it takes a monitor token or an enrollment key as
    a Bearer token.
    """,
    permission: "monitors:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/krm-downloads"},
    risk: :read,
    toolset: :monitors,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id},
        output: %{
          public: true,
          downloads: [
            %{
              os: "linux",
              arch: "x86_64",
              version: "1.4.0",
              size: 7_340_032,
              sha256: "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08",
              url: "https://ket.example.com/krm/v1/download/linux/x86_64"
            }
          ]
        },
        note: "a Ket with one binary"
      }
    ]

  @impl true
  def run(_actor, _input, _opts) do
    downloads =
      for d <- Downloads.list() do
        d
        |> Map.delete(:path)
        |> Map.put(:url, "#{Proposals.public_base()}/krm/v1/download/#{d.os}/#{d.arch}")
      end

    {:ok, %{public: Downloads.public?(), downloads: downloads}}
  end
end
