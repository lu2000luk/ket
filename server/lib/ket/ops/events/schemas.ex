defmodule Ket.Ops.Events.Schemas do
  @moduledoc false
  # shared output schemas and rendering of the `events.*` definition Ops (02 §13)

  alias Ket.Events.Builtin
  alias Ket.Ops.Icon
  alias OpenApiSpex.Schema

  @dt %Schema{type: :string, format: :"date-time", nullable: true}

  def tags,
    do: %Schema{
      type: :array,
      maxItems: 20,
      items: %Schema{type: :string, minLength: 1, maxLength: 50}
    }

  def definition,
    do: %Schema{
      type: :object,
      properties: %{
        name: %Schema{type: :string},
        description: %Schema{type: :string, nullable: true},
        tags: %Schema{type: :array, items: %Schema{type: :string}},
        verified: %Schema{type: :boolean},
        hidden: %Schema{type: :boolean},
        icon: Icon.schema(),
        builtin: %Schema{type: :boolean},
        first_seen: @dt,
        last_seen: @dt,
        volume_30d: %Schema{
          type: :integer,
          description: "events in the last 30 days (bots excluded)"
        }
      }
    }

  def property,
    do: %Schema{
      type: :object,
      properties: %{
        key: %Schema{type: :string},
        type: %Schema{
          type: :string,
          nullable: true,
          description: "string, number, boolean, datetime, array, object or mixed"
        },
        pii: %Schema{type: :string, nullable: true, enum: ["hash", "drop", nil]},
        description: %Schema{type: :string, nullable: true},
        tags: %Schema{type: :array, items: %Schema{type: :string}},
        hidden: %Schema{type: :boolean},
        first_seen: @dt,
        last_seen: @dt
      }
    }

  def render_definition(d) do
    %{
      name: d.name,
      description: d.description,
      tags: d.tags || [],
      verified: d.verified,
      hidden: d.hidden,
      icon: d.icon,
      builtin: Builtin.builtin?(d.name),
      first_seen: d.first_seen,
      last_seen: d.last_seen,
      volume_30d: d.volume_30d
    }
  end

  def render_property(p) do
    Map.take(p, [:key, :type, :pii, :description, :tags, :hidden, :first_seen, :last_seen])
    |> Map.update!(:tags, &(&1 || []))
  end

  # the audit diff of an update: the fields that changed, old and new
  def changes(old, new, fields) do
    for f <- fields,
        Map.get(new, f) != Map.get(old, f),
        into: %{},
        do: {f, [Map.get(old, f), Map.get(new, f)]}
  end
end

defmodule Ket.Ops.Events.ListDefinitions do
  @moduledoc "Op `events.list_definitions` (02 §13, §15)."

  alias Ket.Ops.Events.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "EventsListDefinitionsInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        search: %Schema{type: :string, maxLength: 200, description: "substring of the name"},
        verified: %Schema{type: :boolean},
        hidden: %Schema{
          type: :boolean,
          description: "true: only hidden ones (default: hidden excluded)"
        },
        limit: %Schema{type: :integer, minimum: 1, maximum: 1000, default: 100},
        offset: %Schema{type: :integer, minimum: 0, default: 0}
      },
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Events.Schemas
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "EventsListDefinitionsOutput",
      type: :object,
      properties: %{
        definitions: %Schema{type: :array, items: Schemas.definition()},
        total: Page.total()
      },
      required: [:definitions]
    })
  end

  use Ket.Op,
    name: "events.list_definitions",
    summary: "List a project's event definitions",
    description: """
    Lists the event names a project has seen (discovered hourly from ingested events) or declared, by name:
    description, tags, verified (the strict-schema allowlist), hidden, builtin ($-names Ket defines), first and last
    seen, and the 30-day volume (bots excluded). Filters: search (substring), verified, hidden (default excludes
    hidden ones), limit, offset; total counts every match (page on with offset while it is larger).
    """,
    permission: "events:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/event-definitions"},
    risk: :read,
    toolset: :events,
    core: true,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q", search: "checkout"},
        output: %{
          definitions: [
            %{
              name: "checkout",
              description: "Order placed",
              hidden: false,
              verified: true,
              builtin: false,
              tags: [],
              first_seen: "2026-02-01T10:00:00.000Z",
              last_seen: "2026-03-01T10:00:00.000Z",
              volume_30d: 310
            }
          ],
          total: 1
        },
        note: "by name"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    filters = Ket.Op.params(input)
    defs = Ket.Events.list_definitions(opts[:target].project_id, filters)

    {:ok,
     %{
       definitions: Enum.map(defs, &Schemas.render_definition/1),
       total: Ket.Events.count_definitions(opts[:target].project_id, filters)
     }}
  end
end

defmodule Ket.Ops.Events.GetDefinition do
  @moduledoc "Op `events.get_definition` (02 §13)."

  alias Ket.Events.Builtin
  alias Ket.Ops.Events.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "EventsGetDefinitionInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        name: %Schema{type: :string, minLength: 1, maxLength: 200}
      },
      required: [:project_id, :name],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Events.Schemas

    OpenApiSpex.schema(%{
      title: "EventsGetDefinitionOutput",
      type: :object,
      properties: %{
        definition: Schemas.definition(),
        expected_properties: %Schema{type: :array, items: %Schema{type: :string}},
        required_properties: %Schema{type: :array, items: %Schema{type: :string}}
      },
      required: [:definition]
    })
  end

  use Ket.Op,
    name: "events.get_definition",
    summary: "Describe an event",
    description: """
    One event definition by name, plus, for a built-in ($-prefixed name Ket defines), the properties its SDKs set
    (expected_properties) and the ones ingest checks (required_properties; a missing one is an ingestion warning).
    A built-in that was never seen is returned unsaved.
    """,
    permission: "events:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/event-definitions/:name"},
    risk: :read,
    toolset: :events,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q", name: "$pageview"},
        output: %{
          definition: %{
            name: "$pageview",
            description: nil,
            hidden: false,
            verified: true,
            builtin: true,
            tags: [],
            first_seen: "2026-02-01T10:00:00.000Z",
            last_seen: "2026-03-01T10:00:00.000Z",
            volume_30d: 5400
          },
          expected_properties: ["$current_url", "$referrer"],
          required_properties: []
        },
        note: "a built-in"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, d} <- Ket.Events.get_definition(opts[:target].project_id, input.name) do
      {:ok,
       %{
         definition: Schemas.render_definition(d),
         expected_properties: Builtin.expected(d.name),
         required_properties: Builtin.required(d.name)
       }}
    end
  end
end

defmodule Ket.Ops.Events.UpdateDefinition do
  @moduledoc "Op `events.update_definition` (02 §13, §15)."

  alias Ket.Ops.Events.{GetDefinition, Schemas}
  alias Ket.Ops.Icon
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Events.Schemas

    OpenApiSpex.schema(%{
      title: "EventsUpdateDefinitionInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        name: %Schema{type: :string, minLength: 1, maxLength: 200},
        description: %Schema{
          type: :string,
          maxLength: 2000,
          nullable: true,
          description: "an empty string clears it (null is ignored, as an omitted field)"
        },
        tags: Schemas.tags(),
        verified: %Schema{type: :boolean},
        hidden: %Schema{type: :boolean},
        icon: Icon.input()
      },
      required: [:project_id, :name],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "events.update_definition",
    summary: "Describe, tag, verify or hide an event",
    description: """
    Sets the description, tags, icon (null removes it), verified and hidden flags of an event name (created if never seen, so a schema can
    be declared first). Omitted fields are kept. Verified names are the allowlist of the environment setting
    strict_schema: other names are still stored but marked $unverified. Hidden names leave pickers and lists.
    Applies to every environment of the project at once.
    """,
    permission: "events:write",
    scope: :project,
    input: Input,
    output: GetDefinition.Output,
    http: {:patch, "/api/v1/projects/:project_id/event-definitions/:name"},
    risk: :write,
    toolset: :events,
    idempotent: true,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          name: "checkout",
          description: "Order placed",
          verified: true
        },
        output: %{
          definition: %{
            name: "checkout",
            description: "Order placed",
            hidden: false,
            verified: true,
            builtin: false,
            tags: [],
            first_seen: "2026-02-01T10:00:00.000Z",
            last_seen: "2026-03-01T10:00:00.000Z",
            volume_30d: 310
          },
          expected_properties: [],
          required_properties: []
        },
        note: "verify an event"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    project_id = opts[:target].project_id

    with {:ok, icon} <- Icon.attrs(input, opts),
         attrs =
           input |> Ket.Op.params() |> Map.take([:description, :tags, :verified, :hidden]),
         {:ok, d, old} <-
           Ket.Events.update_definition(project_id, input.name, Map.merge(attrs, icon)) do
      {:ok, %{definition: Schemas.render_definition(d)},
       Schemas.changes(old || %{}, d, [:description, :tags, :verified, :hidden, :icon])}
    end
  end
end

defmodule Ket.Ops.Events.ListProperties do
  @moduledoc "Op `events.list_properties` (02 §13)."

  alias Ket.Ops.Events.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "EventsListPropertiesInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        search: %Schema{type: :string, maxLength: 200, description: "substring of the key"},
        pii: %Schema{
          type: :boolean,
          description: "only PII-tagged (true) or untagged (false) keys"
        },
        hidden: %Schema{type: :boolean},
        limit: %Schema{type: :integer, minimum: 1, maximum: 1000, default: 100},
        offset: %Schema{type: :integer, minimum: 0, default: 0}
      },
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Events.Schemas
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "EventsListPropertiesOutput",
      type: :object,
      properties: %{
        properties: %Schema{type: :array, items: Schemas.property()},
        total: Page.total()
      },
      required: [:properties]
    })
  end

  use Ket.Op,
    name: "events.list_properties",
    summary: "List a project's event properties",
    description: """
    Lists the event property keys a project has seen (discovered hourly with their types: string, number, boolean,
    datetime, array, object or mixed) or declared, by key: pii tag (hash or drop, enforced at ingest),
    description, tags, hidden, first and last seen. Nested keys are dotted paths. Filters: search, pii, hidden,
    limit, offset; total counts every match.
    """,
    permission: "events:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/property-definitions"},
    risk: :read,
    toolset: :events,
    core: true,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q", pii: true},
        output: %{
          properties: [
            %{
              key: "email",
              type: "string",
              description: nil,
              hidden: false,
              tags: [],
              pii: "hash",
              first_seen: "2026-02-01T10:00:00.000Z",
              last_seen: "2026-03-01T10:00:00.000Z"
            }
          ],
          total: 1
        },
        note: "PII keys"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    filters = Ket.Op.params(input)
    props = Ket.Events.list_properties(opts[:target].project_id, filters)

    {:ok,
     %{
       properties: Enum.map(props, &Schemas.render_property/1),
       total: Ket.Events.count_properties(opts[:target].project_id, filters)
     }}
  end
end

defmodule Ket.Ops.Events.UpdateProperty do
  @moduledoc "Op `events.update_property` (02 §13, §3.8)."

  alias Ket.Ops.Events.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Events.Schemas

    OpenApiSpex.schema(%{
      title: "EventsUpdatePropertyInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        key: %Schema{type: :string, minLength: 1, maxLength: 200},
        description: %Schema{
          type: :string,
          maxLength: 2000,
          nullable: true,
          description: "an empty string clears it (null is ignored, as an omitted field)"
        },
        tags: Schemas.tags(),
        hidden: %Schema{type: :boolean},
        pii: %Schema{
          type: :string,
          enum: ["hash", "drop", "none"],
          description:
            "hash: HMAC-SHA256 at ingest; drop: removed at ingest; none: stored as sent"
        }
      },
      required: [:project_id, :key],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Events.Schemas

    OpenApiSpex.schema(%{
      title: "EventsUpdatePropertyOutput",
      type: :object,
      properties: %{property: Schemas.property()},
      required: [:property]
    })
  end

  use Ket.Op,
    name: "events.update_property",
    summary: "Describe, tag or mark a property as PII",
    description: """
    Sets the description, tags, hidden flag and pii tag of an event property key (created if never seen). pii
    hash replaces the value by an HMAC-SHA256 hex digest (a per-environment key) in properties, set and set_once
    of every new event, before it is stored; drop removes it; none stores it as sent. Already stored events are
    not rewritten. An environment's own pii_props setting (ingest.update_settings) overrides the tag.
    """,
    permission: "events:write",
    scope: :project,
    input: Input,
    output: Output,
    http: {:patch, "/api/v1/projects/:project_id/property-definitions/:key"},
    risk: :write,
    confirm: :production,
    toolset: :events,
    idempotent: true,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q", key: "email", pii: "hash"},
        output: %{
          property: %{
            key: "email",
            type: "string",
            description: nil,
            hidden: false,
            tags: [],
            pii: "hash",
            first_seen: "2026-02-01T10:00:00.000Z",
            last_seen: "2026-03-01T10:00:00.000Z"
          }
        },
        note: "hash emails at ingest"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs =
      input
      |> Ket.Op.params()
      |> Map.take([:description, :tags, :hidden, :pii])
      |> Map.replace_lazy(:pii, &if(&1 == "none", do: nil, else: &1))

    with {:ok, p, old} <- Ket.Events.update_property(opts[:target].project_id, input.key, attrs) do
      {:ok, %{property: Schemas.render_property(p)},
       Schemas.changes(old || %{}, p, [:description, :tags, :hidden, :pii])}
    end
  end
end
