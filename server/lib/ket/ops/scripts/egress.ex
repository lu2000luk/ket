defmodule Ket.Ops.ScriptEgress.Settings do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  @rules %Schema{
    type: :array,
    maxItems: 200,
    items: %Schema{type: :string, maxLength: 253},
    description:
      "`api.example.com`, `*.example.com` (subdomains), an IP or a CIDR such as `10.0.0.0/8`"
  }

  def rules, do: @rules

  OpenApiSpex.schema(%{
    title: "ScriptEgressSettings",
    type: :object,
    properties: %{
      project_id: %Schema{type: :string},
      block_private_network: %Schema{
        type: :boolean,
        description: "refuse RFC 1918, CGNAT and ULA targets (default false, OD-29)"
      },
      allow_hosts: %Schema{
        @rules
        | description:
            "when non-empty, the only targets scripts may reach; a matching target may also be private"
      },
      deny_hosts: %Schema{@rules | description: "targets scripts never reach, checked first"}
    }
  })

  @doc false
  def view(project_id, s),
    do: %{
      project_id: project_id,
      block_private_network: s["block_private_network"],
      allow_hosts: s["allow_hosts"],
      deny_hosts: s["deny_hosts"]
    }

  @doc false
  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          block_private_network: false,
          allow_hosts: [],
          deny_hosts: []
        },
        extra
      )
end

defmodule Ket.Ops.ScriptEgress.Get do
  @moduledoc "Op `script_egress.get` (03 §5.5): a project's net.fetch egress settings."
  alias Ket.Ops.ScriptEgress.Settings
  alias Ket.Scripts.EgressPolicy
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ScriptEgressGetInput",
      type: :object,
      properties: %{project_id: %Schema{type: :string, description: "Project id (`prj_...`)"}},
      required: [:project_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "script_egress.get",
    summary: "Read a project's script egress settings",
    description: """
    The project's net.fetch egress settings (OD-29): block_private_network (default false: private ranges are
    reachable, loopback, link-local and metadata never), allow_hosts (empty = any host) and deny_hosts.
    """,
    permission: "scripts:read",
    scope: :project,
    input: Input,
    output: Settings,
    http: {:get, "/api/v1/projects/:project_id/scripts/egress"},
    risk: :read,
    toolset: :scripts,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q"},
        output: Settings.example(),
        note: "the defaults"
      }
    ]

  @impl true
  def run(_actor, _input, opts) do
    t = opts[:target]
    project = Ket.Tenancy.get_project(t.project_id)
    {:ok, Settings.view(t.project_id, EgressPolicy.effective(project.settings))}
  end
end

defmodule Ket.Ops.ScriptEgress.Update do
  @moduledoc "Op `script_egress.update` (03 §5.5): change a project's net.fetch egress settings."
  alias Ket.Ops.ScriptEgress.Settings
  alias Ket.Scripts.EgressPolicy
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ScriptEgressUpdateInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        block_private_network: %Schema{type: :boolean},
        allow_hosts: Settings.rules(),
        deny_hosts: Settings.rules()
      },
      required: [:project_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "script_egress.update",
    summary: "Change a project's script egress settings",
    description: """
    Sets the project's net.fetch egress policy; omitted fields are kept. block_private_network refuses RFC 1918,
    CGNAT and ULA targets. allow_hosts, when non-empty, limits scripts to those targets (and lets a listed private
    target through even when private networks are blocked). deny_hosts are never reached. Entries: a host, *.domain,
    IP or CIDR, at most 200 per list. Loopback, link-local and metadata addresses stay blocked whatever is set.
    Every scripts node applies the change within seconds; redirects are checked hop by hop.
    """,
    permission: "scripts:admin",
    scope: :project,
    input: Input,
    output: Settings,
    http: {:patch, "/api/v1/projects/:project_id/scripts/egress"},
    risk: :egress,
    toolset: :scripts,
    idempotent: true,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          block_private_network: true,
          deny_hosts: ["*.internal.example.com", "10.20.0.0/16"]
        },
        output:
          Settings.example(%{
            block_private_network: true,
            deny_hosts: ["*.internal.example.com", "10.20.0.0/16"]
          }),
        note: "keep scripts off the internal network"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    t = opts[:target]
    changes = Map.delete(Ket.Op.params(input), :project_id)

    with {:ok, project} <- fetch(t.project_id),
         {:ok, new, old} <- EgressPolicy.update(project, changes) do
      {:ok, Settings.view(t.project_id, new), %{scripts_egress: [old, new]}}
    end
  end

  defp fetch(id) do
    case Ket.Tenancy.get_project(id) do
      nil -> {:error, Ket.Error.new(:not_found, "not found")}
      p -> {:ok, p}
    end
  end
end
