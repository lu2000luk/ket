defmodule Ket.Ops.Scripts.List do
  @moduledoc "Op `scripts.list` (03 §18)."
  alias Ket.Ops.Page
  alias Ket.Ops.Scripts.{Schemas, Script}
  alias Ket.Scripts.Store
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.project_input(
        "ScriptsListInput",
        Map.merge(Page.search_input("slug, name or description"), %{
          runtime: %Schema{
            type: :string,
            enum: ~w(js elixir external),
            description: "only this runtime"
          },
          origin: %Schema{
            type: :string,
            enum: ~w(dashboard cli agent template git),
            description: "only scripts created this way"
          }
        })
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ScriptsListOutput",
      type: :object,
      properties: %{
        scripts: %Schema{type: :array, items: Script},
        next: Page.next(),
        total: Page.total()
      }
    })
  end

  use Ket.Op,
    name: "scripts.list",
    summary: "List scripts",
    description: """
    The project's scripts (not deleted), by slug, `limit` per page (default 50); pass `next` as `after` for the next
    page. `q` searches slug, name and description, `runtime` and `origin` narrow; `total` counts the matches.
    Versions are listed with script_versions.list and deployments per environment with
    script_deployments.list.
    """,
    permission: "scripts:read",
    resource_key: {:script, :list},
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/scripts"},
    risk: :read,
    toolset: :scripts,
    core: true,
    examples: [
      %{
        input: %{project_id: Schemas.ids().prj},
        output: %{scripts: [Schemas.script_example()], next: nil, total: 1},
        note: "first page"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, {ss, next, total}} <-
           Store.list_scripts(
             opts[:target].project_id,
             [runtime: input.runtime, origin: input.origin] ++ Page.opts(input)
           ) do
      # R-19: a key whose grants match script slugs sees only those. shortcut: filtered after paging, so a page
      # may come back short; filter in the query if keys with narrow matchers list large projects
      ss = Ket.Authz.filter_keys(actor, "scripts:read", opts[:target], "script", ss, & &1.slug)

      {:ok,
       %{
         scripts: Enum.map(ss, &Schemas.render_script/1),
         next: next,
         total: Page.total(actor, total)
       }}
    end
  end
end

defmodule Ket.Ops.Scripts.Get do
  @moduledoc "Op `scripts.get` (03 §18)."
  alias Ket.Scripts.Store
  import Ecto.Query, only: [from: 2]
  alias Ket.Ops.Scripts.{Schemas, Script}
  alias Ket.Scripts.Deployment

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.project_input(
        "ScriptsGetInput",
        %{id: Schemas.script_ref()},
        [:id]
      )
    )
  end

  use Ket.Op,
    name: "scripts.get",
    summary: "Get a script",
    description: """
    One script by `scr_` id or slug, with `live`: its live deployments (active, paused or quarantined) in every
    environment of the project, per track.
    """,
    permission: "scripts:read",
    resource_key: {:script, {Ket.Ops.Scripts.Schemas, :slug}},
    scope: :project,
    input: Input,
    output: Script,
    http: {:get, "/api/v1/projects/:project_id/scripts/:id"},
    risk: :read,
    toolset: :scripts,
    core: true,
    examples: [
      %{
        input: %{project_id: Schemas.ids().prj, id: "welcome-mail"},
        output: Map.put(Schemas.script_example(), :live, [Schemas.deployment_example()]),
        note: "by slug"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, s} <- Store.get_script(opts[:target].project_id, input.id) do
      live =
        Ket.Repo.all(
          from(d in Deployment,
            where: d.script_id == ^s.id and d.status in ^Deployment.live(),
            order_by: [asc: d.env_id, asc: d.track]
          )
        )

      {:ok,
       Map.put(Schemas.render_script(s), :live, Enum.map(live, &Schemas.render_deployment/1))}
    end
  end
end

defmodule Ket.Ops.Scripts.Create do
  @moduledoc "Op `scripts.create` (03 §18)."
  alias Ket.Ops.Scripts.{Schemas, Script}
  alias Ket.Scripts.Store
  alias OpenApiSpex.Schema

  require Ket.Actor

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.project_input(
        "ScriptsCreateInput",
        %{
          slug: %Schema{
            type: :string,
            description: "unique in the project: lowercase, digits, - and _"
          },
          name: %Schema{type: :string, maxLength: 200},
          description: %Schema{type: :string, maxLength: 2000},
          runtime: %Schema{
            type: :string,
            enum: ["js", "elixir", "external"],
            description:
              "default js; external: the hooks go to a workflow tool (n8n, Node-RED, Activepieces, Windmill, any HTTPS endpoint) named in ket.external.json"
          },
          origin: %Schema{
            type: :string,
            enum: ["dashboard", "cli", "agent", "template", "git"],
            description:
              "default from the caller: agent for agents, cli for API keys, else dashboard"
          }
        },
        [:slug, :name]
      )
    )
  end

  use Ket.Op,
    name: "scripts.create",
    summary: "Create a script",
    description: """
    Creates an empty script in the project. Upload its code with script_versions.create (built on the server),
    then deploy a ready version per environment with scripts.deploy. A slug in use by a live script is a conflict.
    """,
    permission: "scripts:write",
    resource_key: {:script, :slug},
    scope: :project,
    input: Input,
    output: Script,
    http: {:post, "/api/v1/projects/:project_id/scripts"},
    risk: :write,
    toolset: :scripts,
    core: true,
    inert: true,
    examples: [
      %{
        input: %{project_id: Schemas.ids().prj, slug: "welcome-mail", name: "Welcome mail"},
        output: Schemas.script_example(),
        note: "a JS script"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    attrs =
      input
      |> Ket.Op.params()
      |> Map.merge(%{project_id: opts[:target].project_id, created_by: actor.id})
      |> Map.put_new(:origin, origin(actor))
      |> Map.put_new(:runtime, "js")

    with {:ok, s} <- Store.create_script(attrs), do: {:ok, Schemas.render_script(s)}
  end

  defp origin(actor) when Ket.Actor.is_model(actor), do: "agent"
  defp origin(%{kind: :api_key}), do: "cli"
  defp origin(_), do: "dashboard"
end

defmodule Ket.Ops.Scripts.Update do
  @moduledoc "Op `scripts.update` (03 §18)."
  alias Ket.Ops.Scripts.{Schemas, Script}
  alias Ket.Scripts.Store
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.project_input(
        "ScriptsUpdateInput",
        %{
          id: Schemas.script_ref(),
          slug: %Schema{type: :string},
          name: %Schema{type: :string, maxLength: 200},
          description: %Schema{type: :string, maxLength: 2000, nullable: true}
        },
        [:id]
      )
    )
  end

  use Ket.Op,
    name: "scripts.update",
    summary: "Update a script",
    description: """
    Renames a script or changes its slug or description. Code changes are new versions (script_versions.create);
    the runtime cannot change. Hook handlers keep running under the new slug after the next registry reload.
    """,
    permission: "scripts:write",
    resource_key: {:script, {Ket.Ops.Scripts.Schemas, :slug}},
    scope: :project,
    input: Input,
    output: Script,
    http: {:patch, "/api/v1/projects/:project_id/scripts/:id"},
    risk: :write,
    toolset: :scripts,
    core: true,
    idempotent: true,
    examples: [
      %{
        input: %{project_id: Schemas.ids().prj, id: Schemas.ids().scr, name: "Welcome mail v2"},
        output: %{Schemas.script_example() | name: "Welcome mail v2"},
        note: "rename"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, s} <- Store.get_script(opts[:target].project_id, input.id),
         :ok <- renamable(actor, input.slug, opts[:target]),
         attrs =
           input
           |> Map.from_struct()
           |> Map.take([:name, :slug, :description])
           |> Map.reject(&(elem(&1, 1) == nil)),
         {:ok, u} <- Store.update_script(s, attrs, actor.id) do
      changes = for {k, v} <- attrs, Map.get(s, k) != v, into: %{}, do: {k, [Map.get(s, k), v]}
      {:ok, Schemas.render_script(u), changes}
    end
  end

  # R-19: a key matched to some slugs cannot rename a script out of (or into) its reach
  defp renamable(_actor, nil, _target), do: :ok

  defp renamable(actor, slug, target) do
    if Ket.Authz.key_allowed?(actor, "scripts:write", target, {"script", slug}),
      do: :ok,
      else: {:error, Ket.Error.new(:forbidden, "the key's grants do not cover slug #{slug}")}
  end
end

defmodule Ket.Ops.Scripts.Delete do
  @moduledoc "Op `scripts.delete` (03 §18)."
  alias Ket.Ops.Scripts.{Schemas, Script}
  alias Ket.Scripts.Store

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.project_input(
        "ScriptsDeleteInput",
        %{id: Schemas.script_ref()},
        [:id]
      )
    )
  end

  use Ket.Op,
    name: "scripts.delete",
    summary: "Delete a script",
    description: """
    Deletes a script: its live deployments in every environment end (status superseded) and its handlers stop at
    once; versions and deployment history are kept. The slug can be reused afterwards.
    """,
    permission: "scripts:write",
    resource_key: {:script, {Ket.Ops.Scripts.Schemas, :slug}},
    scope: :project,
    input: Input,
    output: Script,
    http: {:delete, "/api/v1/projects/:project_id/scripts/:id"},
    risk: :destructive,
    confirm: :destructive,
    toolset: :scripts,
    undo: :soft_delete,
    examples: [
      %{
        input: %{project_id: Schemas.ids().prj, id: Schemas.ids().scr},
        output: Schemas.script_example(),
        note: "delete"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, s} <- Store.get_script(opts[:target].project_id, input.id),
         :ok <- can_end_deployments(actor, opts[:target], s),
         {:ok, d} <- Store.delete_script(s, actor.id),
         do:
           {:ok, Schemas.render_script(d),
            %{deleted_at: [nil, d.deleted_at], slug: [s.slug, nil]}}
  end

  # deleting ends live deployments, so it needs what ending them needs: scripts:deploy on each of those envs
  defp can_end_deployments(actor, target, s) do
    case Enum.reject(
           Store.live_env_ids(s.id),
           &Ket.Authz.can?(actor, "scripts:deploy", %{target | env_id: &1})
         ) do
      [] ->
        :ok

      envs ->
        {:error,
         Ket.Error.new(
           :forbidden,
           "the script is deployed where you lack scripts:deploy",
           %{permission: "scripts:deploy", env_ids: envs}
         )}
    end
  end
end
