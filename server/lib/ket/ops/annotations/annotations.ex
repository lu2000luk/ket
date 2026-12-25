defmodule Ket.Ops.Annotations.List do
  @moduledoc "Op `annotations.list` (22 §20)."

  alias Ket.Annotations
  alias Ket.Ops.Annotations.{Common, Item}
  alias Ket.Ops.Page

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Annotations.Annotation
    alias Ket.Ops.Annotations.Common
    alias Ket.Ops.Page
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "AnnotationsListInput",
      type: :object,
      properties:
        Map.merge(Page.search_input("text"), %{
          project_id: Common.project(),
          env_id: %Schema{
            type: :string,
            description:
              "only this env's annotations and the project-wide ones (`env_...` or slug)"
          },
          scope: %Schema{type: :string, enum: Annotation.scopes()},
          scope_id: %Schema{type: :string, description: "`dsh_` or `ins_` id (with scope)"},
          kinds: %Schema{type: :array, items: %Schema{type: :string, enum: Annotation.kinds()}},
          from: Common.time("overlapping this range: its start"),
          to: Common.time("overlapping this range: its end"),
          tags: %Schema{
            type: :array,
            maxItems: 20,
            items: %Schema{type: :string},
            description: "any of"
          },
          include_hidden: %Schema{
            type: :boolean,
            description: "also hidden ones and kinds turned off (default false)"
          }
        }),
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Annotations.Item
    alias Ket.Ops.Page
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "AnnotationsPage",
      type: :object,
      properties: %{annotations: %Schema{type: :array, items: Item}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "annotations.list",
    summary: "List chart annotations",
    description: """
    Lists the project's chart annotations newest first: notes members, API keys, SDKs, the CLI and scripts wrote
    (kind manual or api) and automatic ones (deploy, release, flag, experiment, incident, broadcast,
    script_deploy, ai_routing, infra; source auto) and those pulled from Grafana (kind grafana). Filters: env_id
    (that env and project-wide ones), scope/scope_id,
    kinds, from/to (overlapping), tags (any), q (text). Hidden ones and kinds turned off in the settings are left
    out unless include_hidden. Paged with limit/after.
    """,
    permission: "insights:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/annotations"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{project_id: Common.ids().project, from: "2026-12-01T00:00:00Z", limit: 20},
        output: %{annotations: [Item.example()], next: nil},
        note: "this month's annotations"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    pid = opts[:target].project_id

    with {:ok, env} <- Common.env_ref(pid, input.env_id),
         filters = %{
           env_id: env,
           scope: input.scope,
           scope_id: input.scope_id,
           kinds: input.kinds,
           from: input.from,
           to: input.to,
           tags: input.tags,
           q: input.q,
           include_hidden: input.include_hidden
         },
         {:ok, {rows, next}} <- Annotations.list(pid, filters, Page.opts(input)) do
      rules = Annotations.rules(pid)
      {:ok, %{annotations: Enum.map(rows, &Item.view(&1, rules)), next: next}}
    end
  end
end

defmodule Ket.Ops.Annotations.IdInput do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Annotations.Common

  OpenApiSpex.schema(%{
    title: "AnnotationsIdInput",
    type: :object,
    properties: %{project_id: Common.project(), id: Common.id()},
    required: [:project_id, :id],
    additionalProperties: false
  })
end

defmodule Ket.Ops.Annotations.Get do
  @moduledoc "Op `annotations.get` (22 §20)."

  alias Ket.Ops.Annotations.{Common, IdInput, Item}

  use Ket.Op,
    name: "annotations.get",
    summary: "Get a chart annotation",
    description:
      "Returns one annotation of the project: its time or range, text, kind, source, scope, env, tags and " <>
        "whether it shows on charts (visible).",
    permission: "insights:read",
    scope: :project,
    input: IdInput,
    output: Item,
    http: {:get, "/api/v1/projects/:project_id/annotations/:id"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{project_id: Common.ids().project, id: Common.ids().ann},
        output: Item.example(),
        note: "one annotation"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, a} <- Common.fetch(opts[:target], input.id),
         do: {:ok, Common.render(a, opts[:target].project_id)}
  end
end

defmodule Ket.Ops.Annotations.Create do
  @moduledoc "Op `annotations.create` (22 §20)."

  alias Ket.Annotations
  alias Ket.Ops.Annotations.{Common, Item}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Annotations.Common
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "AnnotationsCreateInput",
      type: :object,
      properties:
        Map.merge(Common.writable(), %{
          project_id: Common.project(),
          source: %Schema{
            type: :string,
            enum: ["api", "sdk", "cli"],
            description: "what wrote it, for API keys (default sdk for server keys, else api)"
          }
        }),
      required: [:project_id, :text],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "annotations.create",
    summary: "Add a chart annotation",
    description: """
    Adds a note to the project's time charts: a moment (starts_at, default now) or a range (ends_at), shown on
    every chart of the project (scope project, the default), on a dashboard's tiles (scope dashboard + dsh_ id)
    or wherever an insight shows (scope insight + ins_ id). env_id (id or slug) limits it to one env; null is
    every env; omitted it is the calling server key's or script's env, else every env. text is ≤ 1000 characters
    of inline Markdown. Sends annotation.created.
    """,
    permission: "insights:write",
    scope: :project,
    input: Input,
    output: Item,
    http: {:post, "/api/v1/projects/:project_id/annotations"},
    risk: :write,
    toolset: :insights,
    undo: {:inverse, "annotations.delete"},
    examples: [
      %{
        input: %{
          project_id: Common.ids().project,
          text: "Launched the new checkout",
          env_id: "production",
          tags: ["launch"]
        },
        output: Item.example(),
        note: "mark a launch"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]
    {kind, source} = Common.origin(actor, input.source)
    env_in = if :env_id in (opts[:nulls] || []), do: nil, else: input.env_id || own_env(actor)

    with {:ok, env} <- Common.env_ref(t.project_id, env_in),
         :ok <- Common.scope_ok(t.project_id, input.scope, input.scope_id),
         :ok <- Common.url_ok(input.url),
         {:ok, a} <-
           Annotations.create(t.project_id, %{
             text: input.text,
             starts_at: input.starts_at || DateTime.utc_now(),
             ends_at: input.ends_at,
             scope: input.scope || "project",
             scope_id: input.scope_id,
             env_id: env,
             tags: input.tags || [],
             color: input.color,
             url: input.url,
             kind: kind,
             source: source,
             created_by: actor.id
           }) do
      view = Common.render(a, t.project_id)
      :ok = Common.event("annotation.created", t, actor, view)
      {:ok, view, %{text: [nil, a.text], starts_at: [nil, a.starts_at], env_id: [nil, env]}}
    end
  end

  # a server key or a script marks its own environment unless it says otherwise
  defp own_env(%{kind: kind, env_ids: [env]}) when kind != :member, do: env
  defp own_env(_actor), do: nil
end

defmodule Ket.Ops.Annotations.Update do
  @moduledoc "Op `annotations.update` (22 §20)."

  alias Ket.{Annotations, Error, Op}
  alias Ket.Ops.Annotations.{Common, Item}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Annotations.Common

    OpenApiSpex.schema(%{
      title: "AnnotationsUpdateInput",
      type: :object,
      properties: Map.merge(Common.writable(), %{project_id: Common.project(), id: Common.id()}),
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "annotations.update",
    summary: "Change a chart annotation",
    description: """
    Changes an annotation's text, time (starts_at, ends_at; null ends_at makes it a moment), tags, color, url,
    scope or env (null: every env). Omitted fields are kept. Automatic annotations cannot be edited (hide them
    with annotations.hide). Sends annotation.updated for manual and API ones; synced ones change in Grafana too.
    """,
    permission: "insights:write",
    scope: :project,
    input: Input,
    output: Item,
    http: {:patch, "/api/v1/projects/:project_id/annotations/:id"},
    risk: :write,
    toolset: :insights,
    idempotent: true,
    examples: [
      %{
        input: %{
          project_id: Common.ids().project,
          id: Common.ids().ann,
          text: "Launched checkout v2"
        },
        output: Item.example(%{text: "Launched checkout v2"}),
        note: "fix the text"
      }
    ]

  @fields [:text, :starts_at, :ends_at, :tags, :color, :scope, :scope_id, :env_id, :url]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]

    patch =
      input
      |> Op.params()
      |> Map.take(@fields)
      |> Map.merge(Op.nulls(opts, [:ends_at, :env_id, :url]))

    with {:ok, a} <- Common.fetch(t, input.id),
         :ok <- editable(a),
         {:ok, env} <- Common.env_ref(t.project_id, Map.get(patch, :env_id, a.env_id)),
         :ok <-
           Common.scope_ok(t.project_id, patch[:scope] || a.scope, patch[:scope_id] || a.scope_id),
         :ok <- Common.url_ok(patch[:url]),
         patch = if(Map.has_key?(patch, :env_id), do: %{patch | env_id: env}, else: patch),
         patch = if(patch[:scope] == "project", do: Map.put(patch, :scope_id, nil), else: patch),
         {:ok, new} <- Annotations.update(a, patch) do
      view = Common.render(new, t.project_id)
      :ok = Common.event("annotation.updated", t, actor, view)
      changes = for k <- Map.keys(patch), into: %{}, do: {k, [Map.get(a, k), Map.get(new, k)]}
      {:ok, view, changes}
    end
  end

  defp editable(%{source: "auto"}),
    do:
      {:error,
       Error.new(
         :conflict,
         "automatic annotations cannot be edited; hide it with annotations.hide"
       )}

  defp editable(_a), do: :ok
end

defmodule Ket.Ops.Annotations.Delete do
  @moduledoc "Op `annotations.delete` (22 §20)."

  alias Ket.{Annotations, Error}
  alias Ket.Ops.Annotations.{Common, IdInput, Item}

  use Ket.Op,
    name: "annotations.delete",
    summary: "Delete a chart annotation",
    description:
      "Deletes a manual or API annotation, also in Grafana when it is synced (undo: annotations.create with its " <>
        "fields). Automatic annotations and those Grafana owns are hidden instead (annotations.hide). Sends " <>
        "annotation.deleted.",
    permission: "insights:write",
    scope: :project,
    input: IdInput,
    output: Item,
    http: {:delete, "/api/v1/projects/:project_id/annotations/:id"},
    risk: :destructive,
    toolset: :insights,
    undo: {:inverse, "annotations.create"},
    examples: [
      %{
        input: %{project_id: Common.ids().project, id: Common.ids().ann},
        output: Item.example(),
        note: "delete a note"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]

    with {:ok, a} <- Common.fetch(t, input.id),
         :ok <- deletable(a),
         view = Common.render(a, t.project_id),
         {:ok, _} <- Annotations.delete(a) do
      :ok = Common.event("annotation.deleted", t, actor, view)
      {:ok, view, %{text: [a.text, nil]}}
    end
  end

  defp deletable(%{source: "auto"}),
    do:
      {:error,
       Error.new(:conflict, "automatic annotations are hidden, not deleted: annotations.hide")}

  # the next pull would bring it back; once its integration is gone nobody else can delete it
  defp deletable(%{source: "grafana", grafana: synced}) do
    if Ket.Integrations.any_installed?(Map.keys(synced || %{})),
      do:
        {:error,
         Error.new(
           :conflict,
           "this annotation belongs to Grafana and would come back with the next pull: delete it in Grafana " <>
             "(Ket follows), or hide it here with annotations.hide"
         )},
      else: :ok
  end

  defp deletable(_a), do: :ok
end

defmodule Ket.Ops.Annotations.Hide do
  @moduledoc "Op `annotations.hide` (22 §19)."

  alias Ket.Annotations
  alias Ket.Ops.Annotations.{Common, IdInput, Item}

  use Ket.Op,
    name: "annotations.hide",
    summary: "Hide a chart annotation",
    description:
      "Hides an annotation from charts without deleting it, typically a single automatic one (a noisy deploy); " <>
        "annotations.unhide shows it again. annotations.list returns hidden ones with include_hidden.",
    permission: "insights:write",
    scope: :project,
    input: IdInput,
    output: Item,
    http: {:post, "/api/v1/projects/:project_id/annotations/:id/hide"},
    risk: :write,
    toolset: :insights,
    idempotent: true,
    undo: {:inverse, "annotations.unhide"},
    examples: [
      %{
        input: %{project_id: Common.ids().project, id: Common.ids().ann},
        output:
          Item.example(%{
            hidden: true,
            hidden_at: "2026-12-10T10:00:00.000000Z",
            visible: false
          }),
        note: "hide one"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]

    with {:ok, a} <- Common.fetch(t, input.id),
         {:ok, new} <- Annotations.hide(a, actor.id),
         do: {:ok, Common.render(new, t.project_id), %{hidden_at: [a.hidden_at, new.hidden_at]}}
  end
end

defmodule Ket.Ops.Annotations.Unhide do
  @moduledoc "Op `annotations.unhide` (22 §19)."

  alias Ket.Annotations
  alias Ket.Ops.Annotations.{Common, IdInput, Item}

  use Ket.Op,
    name: "annotations.unhide",
    summary: "Show a hidden chart annotation",
    description: "Shows an annotation hidden with annotations.hide again.",
    permission: "insights:write",
    scope: :project,
    input: IdInput,
    output: Item,
    http: {:post, "/api/v1/projects/:project_id/annotations/:id/unhide"},
    risk: :write,
    toolset: :insights,
    idempotent: true,
    undo: {:inverse, "annotations.hide"},
    examples: [
      %{
        input: %{project_id: Common.ids().project, id: Common.ids().ann},
        output: Item.example(),
        note: "show it again"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    t = opts[:target]

    with {:ok, a} <- Common.fetch(t, input.id),
         {:ok, new} <- Annotations.unhide(a),
         do: {:ok, Common.render(new, t.project_id), %{hidden_at: [a.hidden_at, nil]}}
  end
end
