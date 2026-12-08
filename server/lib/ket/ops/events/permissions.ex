defmodule Ket.Ops.EventPermissions.Schemas do
  @moduledoc false
  # shared schemas and rendering of the `event_permissions.*` Ops (owner feedback 2026-12-05, R-45)

  alias Ket.Events.EventPermission
  alias OpenApiSpex.Schema

  @project "prj_01h455vb4pex5vsknk084sn02q"

  def project, do: @project

  def senders,
    do: %Schema{
      type: :array,
      nullable: true,
      minItems: 1,
      items: %Schema{type: :string, enum: EventPermission.senders()},
      description:
        "sender types allowed: client (publishable key), server (secret key), scripts, dashboard (members, agents), imports (/i/v1/import, historical captures, connectors), krm (resource monitors); null = any"
    }

  def allow,
    do: %Schema{
      type: :array,
      maxItems: 100,
      items: %Schema{type: :string, minLength: 1, maxLength: 200},
      description:
        "only these senders: key_, scr_ or mem_ ids or script slugs; empty = any of the allowed types"
    }

  def schema,
    do: %Schema{
      type: :object,
      nullable: true,
      additionalProperties: true,
      description:
        "property schema: {required: [key], properties: {key: string|number|integer|boolean|object|array|any}, additional: false refuses unlisted non-$ keys}; null = none"
    }

  def rate_limit,
    do: %Schema{
      type: :object,
      nullable: true,
      additionalProperties: true,
      description:
        "{limit: 1..1000000, window_s: 1..86400, by: sender (default) | distinct_id}, per node; null = none"
    }

  def permission,
    do: %Schema{
      type: :object,
      properties: %{
        pattern: %Schema{type: :string, description: "event name, or a glob (* matches any run)"},
        senders: senders(),
        allow: allow(),
        schema: schema(),
        rate_limit: rate_limit(),
        enabled: %Schema{type: :boolean},
        description: %Schema{type: :string, nullable: true},
        inserted_at: %Schema{type: :string, format: :"date-time", nullable: true},
        updated_at: %Schema{type: :string, format: :"date-time", nullable: true}
      }
    }

  def render(p),
    do: %{
      pattern: p.pattern,
      senders: p.senders,
      allow: p.allow || [],
      schema: p.schema,
      rate_limit: p.rate_limit,
      enabled: p.enabled,
      description: p.description,
      inserted_at: p.inserted_at,
      updated_at: p.updated_at
    }

  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          pattern: "billing.*",
          senders: ["server", "scripts"],
          allow: [],
          schema: %{"required" => ["amount"], "properties" => %{"amount" => "number"}},
          rate_limit: %{"limit" => 100, "window_s" => 60, "by" => "sender"},
          enabled: true,
          description: "billing events come from the backend only",
          inserted_at: "2026-12-05T10:00:00Z",
          updated_at: "2026-12-05T10:00:00Z"
        },
        extra
      )

  # nested JSON values with string keys, as the edge reads them
  def json(m) when is_map(m) and not is_struct(m),
    do: Map.new(m, fn {k, v} -> {to_string(k), json(v)} end)

  def json(l) when is_list(l), do: Enum.map(l, &json/1)
  def json(v), do: v
end

defmodule Ket.Ops.EventPermissions.List do
  @moduledoc "Op `event_permissions.list` (owner feedback 2026-12-05, R-45)."

  alias Ket.Ops.EventPermissions.Schemas
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "EventPermissionsListInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          project_id: %Schema{type: :string, description: "Project id (`prj_...`)"}
        }),
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.EventPermissions.Schemas
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "EventPermissionsListOutput",
      type: :object,
      properties: %{
        permissions: %Schema{type: :array, items: Schemas.permission()},
        next: Page.next()
      },
      required: [:permissions]
    })
  end

  use Ket.Op,
    name: "event_permissions.list",
    summary: "List event send permissions",
    description: """
    Lists a project's event send permissions by pattern (an event name or a * glob; a glob not starting with $
    never matches $ built-ins): the sender types allowed, the allowlist of keys, scripts and members, the property
    schema and the rate limit. Ingest rejects what a rule denies: 403 for HTTP batches with nothing accepted, a
    rejected item (event_forbidden, event_schema_violation, event_rate_limited) otherwise, an error for scripts;
    rejections count in ingest.list_warnings under those codes and the event name. An exact name wins over globs,
    then the longest glob. Paged with limit and after.
    """,
    permission: "events:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/event-permissions"},
    risk: :read,
    toolset: :events,
    examples: [
      %{
        input: %{project_id: Schemas.project()},
        output: %{permissions: [Schemas.example()], next: nil},
        note: "billing events only from the backend"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    limit = input.limit || 50
    after_ = decode(input.after)

    rows =
      opts[:target].project_id
      |> Ket.Events.list_permissions()
      |> Enum.drop_while(&(after_ && &1.pattern <= after_))

    page = Enum.take(rows, limit)
    next = if length(rows) > limit, do: Base.url_encode64(List.last(page).pattern)
    {:ok, %{permissions: Enum.map(page, &Schemas.render/1), next: next}}
  end

  defp decode(nil), do: nil

  defp decode(cursor) do
    case Base.url_decode64(cursor) do
      {:ok, p} -> p
      :error -> nil
    end
  end
end

defmodule Ket.Ops.EventPermissions.Set do
  @moduledoc "Op `event_permissions.set` (owner feedback 2026-12-05, R-45)."

  alias Ket.Ops.EventPermissions.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.EventPermissions.Schemas

    OpenApiSpex.schema(%{
      title: "EventPermissionsSetInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        pattern: %Schema{type: :string, minLength: 1, maxLength: 200},
        senders: Schemas.senders(),
        allow: Schemas.allow(),
        schema: Schemas.schema(),
        rate_limit: Schemas.rate_limit(),
        enabled: %Schema{type: :boolean},
        description: %Schema{type: :string, maxLength: 2000, nullable: true}
      },
      required: [:project_id, :pattern],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.EventPermissions.Schemas

    OpenApiSpex.schema(%{
      title: "EventPermissionsSetOutput",
      type: :object,
      properties: %{permission: Schemas.permission()},
      required: [:permission]
    })
  end

  use Ket.Op,
    name: "event_permissions.set",
    summary: "Set who may send an event",
    description: """
    Creates or changes the send permission of an event name or * glob in a project (every environment): senders
    (client, server, scripts, dashboard, imports, krm; null = any), allow (key_, scr_, mem_ ids or script slugs; empty
    = any sender of an allowed type), schema ({required, properties: {key: type}, additional}), rate_limit ({limit,
    window_s, by: sender | distinct_id}), enabled. Omitted fields keep their value; null clears senders, schema and
    rate_limit. The edge applies it within seconds. A denied send is rejected, never stored.
    """,
    permission: "events:write",
    scope: :project,
    input: Input,
    output: Output,
    http: {:put, "/api/v1/projects/:project_id/event-permissions/:pattern"},
    risk: :write,
    toolset: :events,
    idempotent: true,
    undo: {:inverse, "event_permissions.delete"},
    examples: [
      %{
        input: %{
          project_id: Schemas.project(),
          pattern: "billing.*",
          senders: ["server", "scripts"],
          schema: %{"required" => ["amount"], "properties" => %{"amount" => "number"}},
          rate_limit: %{"limit" => 100, "window_s" => 60}
        },
        output: %{permission: Schemas.example()},
        note: "billing events only from the backend and scripts, with an amount"
      }
    ]

  @fields [:senders, :allow, :schema, :rate_limit, :enabled, :description]

  @impl true
  def run(_actor, input, opts) do
    attrs =
      input
      |> Ket.Op.params()
      |> Map.merge(Ket.Op.nulls(opts, [:senders, :schema, :rate_limit, :description]))
      |> Map.take(@fields)
      |> Map.new(fn {k, v} -> {k, Schemas.json(v)} end)

    with {:ok, p, old} <-
           Ket.Events.put_permission(opts[:target].project_id, input.pattern, attrs) do
      {:ok, %{permission: Schemas.render(p)},
       for(
         f <- @fields,
         Map.get(old || %{}, f) != Map.get(p, f),
         into: %{pattern: [nil, p.pattern]},
         do: {f, [Map.get(old || %{}, f), Map.get(p, f)]}
       )}
    end
  end
end

defmodule Ket.Ops.EventPermissions.Delete do
  @moduledoc "Op `event_permissions.delete` (owner feedback 2026-12-05, R-45)."

  alias Ket.Ops.EventPermissions.{Schemas, Set}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "EventPermissionsDeleteInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        pattern: %Schema{type: :string, minLength: 1, maxLength: 200}
      },
      required: [:project_id, :pattern],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "event_permissions.delete",
    summary: "Remove an event send permission",
    description:
      "Removes the send permission of a pattern: every sender may send the events it covered again (unless another glob matches).",
    permission: "events:write",
    scope: :project,
    input: Input,
    output: Set.Output,
    http: {:delete, "/api/v1/projects/:project_id/event-permissions/:pattern"},
    risk: :write,
    toolset: :events,
    undo: :irreversible,
    examples: [
      %{
        input: %{project_id: Schemas.project(), pattern: "billing.*"},
        output: %{permission: Schemas.example()},
        note: "lift the billing restriction"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, p} <- Ket.Events.delete_permission(opts[:target].project_id, input.pattern) do
      {:ok, %{permission: Schemas.render(p)}, %{deleted: [p.pattern, nil]}}
    end
  end
end
