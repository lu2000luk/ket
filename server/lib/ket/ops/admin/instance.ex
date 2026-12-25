defmodule Ket.Ops.Admin.InstanceSettings do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Config.Instance
  alias Ket.Ops.Admin.Restart
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "InstanceSettingsOutput",
    type: :object,
    properties: %{
      settings: %Schema{
        type: :array,
        items: %Schema{
          type: :object,
          properties: %{
            key: %Schema{type: :string},
            env_var: %Schema{type: :string, description: "the KET_* variable that overrides it"},
            type: %Schema{type: :string, enum: ["bool", "integer", "string", "list", "enum"]},
            unit: %Schema{
              type: :string,
              nullable: true,
              enum: ["bytes", "MB", "s", "ms", "days", nil]
            },
            min: %Schema{type: :integer, nullable: true},
            max: %Schema{type: :integer, nullable: true},
            options: %Schema{type: :array, nullable: true, items: %Schema{type: :string}},
            value: %Schema{description: "effective value", nullable: true},
            default: %Schema{nullable: true},
            source: %Schema{type: :string, enum: ["env", "instance", "default"]},
            restart: %Schema{
              type: :boolean,
              description: "read when a process starts: a change applies after a restart"
            }
          }
        }
      },
      restart_allowed: %Schema{
        type: :boolean,
        description: "KET_ALLOW_DASHBOARD_RESTART: instance.restart is available"
      }
    }
  })

  @doc false
  def view,
    do: %{
      settings: Instance.view(),
      restart_allowed: Restart.allowed?()
    }

  @doc false
  def example,
    do: %{
      settings: [
        %{
          key: "workerd_procs",
          env_var: "KET_WORKERD_PROCS",
          type: "integer",
          min: 1,
          unit: nil,
          value: 4,
          default: 1,
          source: "instance",
          restart: true
        },
        %{
          key: "scripts_allow_http",
          env_var: "KET_SCRIPTS_ALLOW_HTTP",
          type: "bool",
          value: false,
          default: false,
          source: "env",
          restart: false
        }
      ],
      restart_allowed: false
    }
end

defmodule Ket.Ops.Admin.SettingsGet do
  @moduledoc "Op `instance_settings.get`: the instance-editable boot settings, their effective values and sources."
  alias Ket.Ops.Admin.{Input, InstanceSettings}

  use Ket.Op,
    name: "instance_settings.get",
    summary: "The instance settings and where each value comes from",
    description: """
    The boot settings an instance admin can also store in the instance (worker counts, private-network egress,
    WAL and spool caps, retention days, session length, trusted proxies and CDN geo headers, MCP, public URL, ...): each with its KET_* variable,
    type and unit, effective value, default, source (env: the variable is set and wins, read-only; instance:
    stored; default) and restart (true: the change applies after an instance restart). restart_allowed: instance.restart is available.
    Needs instance admin.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: InstanceSettings,
    http: {:get, "/api/v1/orgs/:org_id/admin/settings"},
    risk: :read,
    exposure: [:rest, :mcp],
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q"},
        output: InstanceSettings.example(),
        note: "two of the settings"
      }
    ]

  @impl true
  def run(_actor, _input, _opts), do: {:ok, InstanceSettings.view()}
end

defmodule Ket.Ops.Admin.SettingsUpdate do
  @moduledoc "Op `instance_settings.update`: stores instance settings (env vars still win)."
  alias Ket.Config.Instance
  alias Ket.Ops.Admin.InstanceSettings

  @keys Keyword.keys(Ket.Config.instance_settings())

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias OpenApiSpex.Schema

    @props Map.new(Ket.Config.instance_settings(), fn {k, _} ->
             {var, type} = Ket.Config.var(k)

             {k,
              %{
                Map.get(
                  %{
                    bool: %Schema{type: :boolean, nullable: true},
                    on_off: %Schema{type: :boolean, nullable: true},
                    pos_int: %Schema{type: :integer, minimum: 1, nullable: true},
                    non_neg_int: %Schema{type: :integer, minimum: 0, nullable: true},
                    cidrs: %Schema{type: :array, items: %Schema{type: :string}, nullable: true},
                    proxies: %Schema{type: :array, items: %Schema{type: :string}, nullable: true},
                    ip_headers: %Schema{
                      type: :array,
                      items: %Schema{type: :string},
                      nullable: true
                    },
                    geo_custom_headers: %Schema{
                      type: :array,
                      items: %Schema{type: :string},
                      nullable: true
                    },
                    geo_headers: %Schema{
                      type: :string,
                      enum: ~w(auto off cloudflare vercel cloudfront fastly custom),
                      nullable: true
                    },
                    geo_source: %Schema{
                      type: :string,
                      enum: ~w(headers_then_geoip geoip headers),
                      nullable: true
                    },
                    mcp_profile: %Schema{
                      type: :string,
                      enum: ["full", "docs-only"],
                      nullable: true
                    },
                    docs_auto_refresh: %Schema{
                      type: :string,
                      enum: ~w(off daily weekly),
                      nullable: true
                    }
                  },
                  type,
                  case type do
                    {:int, min, max} ->
                      %Schema{type: :integer, minimum: min, maximum: max, nullable: true}

                    _ ->
                      %Schema{type: :string, nullable: true}
                  end
                )
                | description: "#{var}; null clears back to the default"
              }}
           end)

    OpenApiSpex.schema(%{
      title: "InstanceSettingsUpdateInput",
      type: :object,
      properties:
        Map.put(@props, :org_id, %Schema{
          type: :string,
          description: "Org id (`org_...`) the call is audited under"
        }),
      required: [:org_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "instance_settings.update",
    summary: "Store instance settings",
    description: """
    Stores instance settings (see instance_settings.get for the keys) in the app DB; null clears one back to its
    default. Values take the same form and checks as their KET_* variable (mcp_profile full | docs-only,
    trusted_proxies a list of IPs/CIDRs and presets); a setting whose variable is set is refused (the environment
    wins). Applied on every node at once: settings with restart true take effect after instance.restart. Needs instance
    admin; audited.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: InstanceSettings,
    http: {:patch, "/api/v1/orgs/:org_id/admin/settings"},
    risk: :write,
    exposure: [:rest, :mcp],
    toolset: :projects,
    idempotent: true,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q", workerd_procs: 4},
        output: InstanceSettings.example(),
        note: "four script workers after the next restart"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    changes =
      input
      |> Ket.Op.params()
      |> Map.merge(Ket.Op.nulls(opts, @keys))
      |> Map.take(@keys)

    case Instance.update(changes) do
      {:ok, diff} -> {:ok, InstanceSettings.view(), diff}
      {:error, msg} -> {:error, Ket.Error.new(:invalid_input, msg)}
    end
  end
end

defmodule Ket.Ops.Admin.Restart do
  @moduledoc "Op `instance.restart` (KET_ALLOW_DASHBOARD_RESTART)."
  alias Ket.Ops.Admin.Input
  alias OpenApiSpex.Schema

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "InstanceRestartOutput",
      type: :object,
      properties: %{
        nodes: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "nodes restarting"
        }
      }
    })
  end

  use Ket.Op,
    name: "instance.restart",
    summary: "Restart every node of the instance",
    description: """
    Restarts every node of the instance about a second after answering: the BEAM reboots in place, so env vars and
    stored instance settings are read again (settings with restart true take effect). Requests in flight fail and
    the dashboard is away until the nodes are back. Unavailable unless KET_ALLOW_DASHBOARD_RESTART (default: the
    value of KET_ALLOW_DASHBOARD_UPLOAD_ELIXIR_PLUGINS) is true. Needs instance admin; audited.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/admin/restart"},
    risk: :destructive,
    exposure: [:rest, :mcp],
    toolset: :projects,
    sensitive: true,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q"},
        output: %{nodes: ["ket@10.0.0.4"]},
        note: "apply restart-only settings"
      }
    ]

  @doc "Whether the dashboard may restart the instance (`KET_ALLOW_DASHBOARD_RESTART`)."
  def allowed?, do: Application.get_env(:ket, :boot, [])[:allow_dashboard_restart] == true

  @impl true
  def run(_actor, _input, opts) do
    if allowed?() do
      nodes = [node() | Node.list()]

      # tests pass `restart:`; after commit, so the audit row is written and the answer leaves first
      restart = Keyword.get(opts, :restart, &restart/1)
      Ket.Repo.after_commit(fn -> restart.(nodes) end)
      {:ok, %{nodes: Enum.map(nodes, &to_string/1)}}
    else
      {:error,
       Ket.Error.new(
         :unavailable,
         "restarting from the dashboard is turned off (KET_ALLOW_DASHBOARD_RESTART=false)"
       )}
    end
  end

  # `:init.restart/0` reboots the BEAM inside the same OS process (same boot script and args): in the Docker release
  # the container never exits, so no restart policy is needed, and under dev-win's `elixir -S mix run --no-halt` the
  # same args run mix again in the same dmix container (a `System.stop/1` would end that container for good).
  defp restart(nodes) do
    :erpc.multicast(nodes -- [node()], :init, :restart, [])

    Task.start(fn ->
      Process.sleep(1_000)
      :init.restart()
    end)
  end
end
