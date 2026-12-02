defmodule Ket.Ops.Plugins.Schemas do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "Plugin",
    type: :object,
    properties: %{
      app: %Schema{type: :string, nullable: true, description: "OTP application name"},
      key: %Schema{
        type: :string,
        nullable: true,
        description: "load key `plugin:<app>` (handler version_key)"
      },
      vsn: %Schema{type: :string, nullable: true},
      path: %Schema{type: :string, description: "the app's ebin directory"},
      status: %Schema{
        type: :string,
        enum: ["loaded", "library", "error"],
        description:
          "library: an app without ket_plugin_api (a dependency), only put on the code path"
      },
      error: %Schema{type: :string, nullable: true},
      hooks: %Schema{type: :array, items: %Schema{type: :object, description: "{id, options}"}},
      ext_functions: %Schema{type: :array, items: %Schema{type: :string}}
    }
  })

  @fields ~w(app key vsn path status error hooks ext_functions)a

  @doc false
  def render(p), do: Map.merge(Map.from_keys(@fields, nil), Map.take(p, @fields))

  @doc false
  def example,
    do: %{
      app: "ket_ldap",
      key: "plugin:ket_ldap",
      vsn: "1.0.0",
      path: "/var/lib/ket/plugins/ket_ldap-1.0.0/ebin",
      status: "loaded",
      error: nil,
      hooks: [%{id: "crash.report", options: %{}}],
      ext_functions: ["ldap_lookup"]
    }

  @doc false
  def output(title),
    do: %{
      title: title,
      type: :object,
      properties: %{
        dir: %Schema{type: :string, nullable: true, description: "KET_PLUGINS_DIR"},
        enabled: %Schema{type: :boolean, description: "KET_PLUGINS_ENABLED"},
        files_editable: %Schema{
          type: :boolean,
          description:
            "KET_ALLOW_DASHBOARD_UPLOAD_ELIXIR_PLUGINS: the plugin_files.* Ops are available"
        },
        plugins: %Schema{type: :array, items: __MODULE__}
      }
    }

  @doc false
  def input(title),
    do: %{
      title: title,
      type: :object,
      properties: %{org_id: %Schema{type: :string, description: "Org id (`org_...`)"}},
      required: [:org_id],
      additionalProperties: false
    }
end

defmodule Ket.Ops.Plugins.List do
  @moduledoc "Op `plugins.list` (03 §13 Compiled plugins)."
  alias Ket.Ops.PluginFiles.Files
  alias Ket.Ops.Plugins.Schemas
  alias Ket.Scripts.ElixirHooks

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(Schemas.input("PluginsListInput"))
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(Schemas.output("PluginsListOutput"))
  end

  use Ket.Op,
    name: "plugins.list",
    summary: "List compiled plugins",
    description: """
    The compiled Elixir plugins of this install: OTP apps in KET_PLUGINS_DIR (built against this release's
    OTP/Elixir, .app env ket_plugin_api: 1) as the answering node loaded them, each with its status, load error,
    hook ids and ext functions; an app without ket_plugin_api (a Hex dependency) is a library on the code path.
    Plugins are trusted operator code inside the server; they run one version at a time (stable track only). Deploy
    one through an elixir script's script_versions.create with plugin.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/plugins"},
    risk: :read,
    toolset: :scripts,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q"},
        output: %{dir: "/var/lib/ket/plugins", enabled: true, plugins: [Schemas.example()]},
        note: "every plugin"
      }
    ]

  @impl true
  def run(_actor, _input, _opts),
    do:
      {:ok,
       %{
         dir: ElixirHooks.plugins_dir(),
         enabled: ElixirHooks.enabled?(),
         files_editable: Files.allowed?(),
         plugins: Enum.map(ElixirHooks.plugins(), &Schemas.render/1)
       }}
end

defmodule Ket.Ops.Plugins.Reload do
  @moduledoc "Op `plugins.reload` (03 §13 Compiled plugins): org owner/admin, audited."
  alias Ket.Ops.Plugins.Schemas
  alias Ket.Scripts.ElixirHooks

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(Schemas.input("PluginsReloadInput"))
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(Schemas.output("PluginsReloadOutput"))
  end

  use Ket.Op,
    name: "plugins.reload",
    summary: "Reload compiled plugins",
    description: """
    Unloads every compiled plugin and loads KET_PLUGINS_DIR again on every node, without a restart: copy a new
    build of a plugin app into the directory, then call this. A plugin keeps its module names, so invocations still
    running its old code are killed when the new code loads; reload when it is idle. Returns
    the answering node's plugin reports (status and load error per app). Unavailable when no directory is set or
    KET_PLUGINS_ENABLED is false.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/plugins/reload"},
    risk: :write,
    toolset: :scripts,
    idempotent: true,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q"},
        output: %{dir: "/var/lib/ket/plugins", enabled: true, plugins: [Schemas.example()]},
        note: "pick up a new build"
      }
    ]

  @impl true
  def run(_actor, _input, _opts) do
    with {:ok, reports} <- ElixirHooks.reload_plugins() do
      {:ok,
       %{
         dir: ElixirHooks.plugins_dir(),
         enabled: true,
         plugins: Enum.map(reports, &Schemas.render/1)
       }, %{plugins: [nil, Enum.map(reports, &{&1.app || &1.path, &1.status}) |> Map.new()]}}
    end
  end
end
