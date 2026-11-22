defmodule Ket.Ops.ConfigVars.Schemas do
  @moduledoc false
  alias OpenApiSpex.Schema

  @ts "2026-03-01T10:00:00.000Z"
  @prj "prj_01h455vb4pex5vsknk084sn02q"
  @env "env_01h455vb4pex5vsknk084sn02q"
  @cfg "cfg_01h455vb4pex5vsknk084sn02q"

  def project_id, do: %Schema{type: :string, description: "Project id (`prj_...`)"}
  def env_id, do: %Schema{type: :string, description: "Environment id (`env_...`)"}

  def key,
    do: %Schema{
      type: :string,
      description:
        "the var's key, `[A-Za-z_][A-Za-z0-9_]{0,63}` (or its `cfg_` id); scripts read `ctx.config.<key>`"
    }

  def type,
    do: %Schema{
      type: :string,
      enum: ["string", "number", "boolean", "json"],
      description: "the type every value and the default must have"
    }

  def value(desc), do: %Schema{description: desc, nullable: true}

  def ids, do: %{project_id: @prj, env_id: @env}

  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: @cfg,
          project_id: @prj,
          key: "maxFreeUserDiscount",
          type: "number",
          description: "cap of the free-user discount (%)",
          default: 10,
          values: [
            %{
              env_id: @env,
              value: 25,
              updated_by: "member:mem_01h455vb4pex5vsknk084sn02q",
              updated_at: @ts
            }
          ],
          created_at: @ts,
          updated_at: @ts
        },
        extra
      )

  @doc false
  def view(var, values) do
    %{
      id: var.id,
      project_id: var.project_id,
      key: var.key,
      type: Atom.to_string(var.type),
      description: var.description,
      default: var.default_value && var.default_value["v"],
      values: Map.get(values, var.id, []),
      created_at: var.inserted_at,
      updated_at: var.updated_at
    }
  end

  @doc false
  def view(var), do: view(var, Ket.ConfigVars.values([var.id]))

  @doc false
  def by(%Ket.Actor{kind: kind, id: id}), do: "#{kind}:#{id}"
end

defmodule Ket.Ops.ConfigVars.ConfigVar do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.ConfigVars.Schemas
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "ConfigVar",
    type: :object,
    description: "a project config var with its value in each environment that sets one",
    properties: %{
      id: %Schema{type: :string, description: "`cfg_` id"},
      project_id: %Schema{type: :string},
      key: %Schema{type: :string},
      type: Schemas.type(),
      description: %Schema{type: :string, nullable: true},
      default: Schemas.value("the default (null: none), used where an environment sets no value"),
      values: %Schema{
        type: :array,
        items: %Schema{
          type: :object,
          properties: %{
            env_id: %Schema{type: :string},
            value: Schemas.value("the value in this environment"),
            updated_by: %Schema{type: :string},
            updated_at: %Schema{type: :string, format: :"date-time"}
          }
        }
      },
      created_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })
end

defmodule Ket.Ops.ConfigVars.Create do
  @moduledoc "Op `config_vars.create` (03 §11, §18)."
  alias Ket.Ops.ConfigVars.{ConfigVar, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ConfigVarsCreateInput",
      type: :object,
      properties: %{
        project_id: Schemas.project_id(),
        key: %Schema{type: :string, maxLength: 64, description: "`[A-Za-z_][A-Za-z0-9_]{0,63}`"},
        type: Schemas.type(),
        description: %Schema{type: :string, maxLength: 1000},
        default: Schemas.value("a value of `type`, used where an environment sets none"),
        values: %Schema{
          type: :object,
          additionalProperties: Schemas.value("a value of `type`"),
          description: "initial values: `{env_id: value}`"
        }
      },
      required: [:project_id, :key, :type],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "config_vars.create",
    summary: "Create a config var",
    description: """
    Creates a typed config var of the project (type string, number, boolean or json), with an optional default and
    optional per-environment values (`values: {env_id: value}`). Scripts read it as `ctx.config.<key>`: the
    environment's value, else the default, else null. Each value is at most 16 KiB of JSON and one environment's
    whole config at most 64 KiB. Config vars are plain settings: put credentials in secrets instead.
    """,
    permission: "config:write",
    scope: :project,
    input: Input,
    output: ConfigVar,
    http: {:post, "/api/v1/projects/:project_id/config_vars"},
    risk: :write,
    toolset: :scripts,
    undo: {:inverse, "config_vars.delete"},
    examples: [
      %{
        input: %{
          project_id: Schemas.ids().project_id,
          key: "maxFreeUserDiscount",
          type: "number",
          default: 10,
          values: %{Schemas.ids().env_id => 25}
        },
        output: Schemas.example(),
        note: "a number with a default and a production value"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, var} <-
           Ket.ConfigVars.create(opts[:target], Ket.Op.params(input), Schemas.by(actor)) do
      {:ok, Schemas.view(var), %{key: [nil, var.key], type: [nil, input.type]}}
    end
  end
end

defmodule Ket.Ops.ConfigVars.List do
  @moduledoc "Op `config_vars.list` (03 §5.4 `config.get` app-API form, §11)."
  alias Ket.Ops.ConfigVars.{ConfigVar, Schemas}
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ConfigVarsListInput",
      type: :object,
      properties: Map.merge(%{project_id: Schemas.project_id()}, Page.input()),
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ConfigVarsListOutput",
      type: :object,
      properties: %{config_vars: %Schema{type: :array, items: ConfigVar}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "config_vars.list",
    summary: "List config vars",
    description: """
    Lists the project's config vars by key, `limit` per page (default 50; pass `next` as `after`), each with its
    type, default and the value of every environment that sets one. config_vars.resolve shows one environment's
    config exactly as scripts see it.
    """,
    permission: "config:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/config_vars"},
    risk: :read,
    toolset: :scripts,
    examples: [
      %{
        input: %{project_id: Schemas.ids().project_id},
        output: %{config_vars: [Schemas.example()], next: nil},
        note: "every config var"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {vars, next}} <-
           Ket.ConfigVars.page(opts[:target].project_id, Page.opts(input)) do
      values = Ket.ConfigVars.values(Enum.map(vars, & &1.id))
      {:ok, %{config_vars: Enum.map(vars, &Schemas.view(&1, values)), next: next}}
    end
  end
end

defmodule Ket.Ops.ConfigVars.Get do
  @moduledoc "Op `config_vars.get` (03 §11)."
  alias Ket.Ops.ConfigVars.{ConfigVar, Schemas}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ConfigVarsGetInput",
      type: :object,
      properties: %{project_id: Schemas.project_id(), key: Schemas.key()},
      required: [:project_id, :key],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "config_vars.get",
    summary: "Get a config var",
    description:
      "One config var of the project by key or `cfg_` id: type, default and every environment's value.",
    permission: "config:read",
    scope: :project,
    input: Input,
    output: ConfigVar,
    http: {:get, "/api/v1/projects/:project_id/config_vars/:key"},
    risk: :read,
    toolset: :scripts,
    examples: [
      %{
        input: %{project_id: Schemas.ids().project_id, key: "maxFreeUserDiscount"},
        output: Schemas.example(),
        note: "one var"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, var} <- Ket.ConfigVars.get(opts[:target].project_id, input.key),
         do: {:ok, Schemas.view(var)}
  end
end

defmodule Ket.Ops.ConfigVars.Update do
  @moduledoc "Op `config_vars.update` (03 §11, §18)."
  alias Ket.Ops.ConfigVars.{ConfigVar, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ConfigVarsUpdateInput",
      type: :object,
      properties: %{
        project_id: Schemas.project_id(),
        key: Schemas.key(),
        new_key: %Schema{
          type: :string,
          maxLength: 64,
          description: "rename (scripts reading the old key then see nothing)"
        },
        type: Schemas.type(),
        description: %Schema{type: :string, maxLength: 1000},
        default: Schemas.value("a new default of the (new) type"),
        clear_default: %Schema{type: :boolean, description: "remove the default"}
      },
      required: [:project_id, :key],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "config_vars.update",
    summary: "Update a config var",
    description: """
    Changes a config var's description, key (`new_key`), type or default (`default`, or `clear_default: true`).
    A type change needs every stored value and the default to be of the new type already (else invalid_input
    naming the environments). Every environment of the project picks the change up at once.
    """,
    permission: "config:write",
    scope: :project,
    input: Input,
    output: ConfigVar,
    http: {:patch, "/api/v1/projects/:project_id/config_vars/:key"},
    risk: :write,
    toolset: :scripts,
    examples: [
      %{
        input: %{project_id: Schemas.ids().project_id, key: "maxFreeUserDiscount", default: 15},
        output: Schemas.example(%{default: 15}),
        note: "raise the default"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs =
      %{}
      |> put(:key, input.new_key)
      |> put(:type, input.type)
      |> put(:description, input.description)
      |> put(:default, input.default)
      |> then(&if(input.clear_default, do: Map.put(&1, :default, nil), else: &1))

    with {:ok, var, changes} <- Ket.ConfigVars.update(opts[:target].project_id, input.key, attrs),
         do: {:ok, Schemas.view(var), changes}
  end

  defp put(map, _k, nil), do: map
  defp put(map, k, v), do: Map.put(map, k, v)
end

defmodule Ket.Ops.ConfigVars.Delete do
  @moduledoc "Op `config_vars.delete` (03 §11, §18)."
  alias Ket.Ops.ConfigVars.{ConfigVar, Schemas}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ConfigVarsDeleteInput",
      type: :object,
      properties: %{project_id: Schemas.project_id(), key: Schemas.key()},
      required: [:project_id, :key],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "config_vars.delete",
    summary: "Delete a config var",
    description: """
    Deletes the config var and its value in every environment; scripts reading it get undefined from then on.
    The key can be created again. Cannot be undone.
    """,
    permission: "config:write",
    scope: :project,
    input: Input,
    output: ConfigVar,
    http: {:delete, "/api/v1/projects/:project_id/config_vars/:key"},
    risk: :destructive,
    toolset: :scripts,
    confirm: :destructive,
    undo: :irreversible,
    examples: [
      %{
        input: %{project_id: Schemas.ids().project_id, key: "maxFreeUserDiscount"},
        output: Schemas.example(%{values: []}),
        note: "retire a setting"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, var} <- Ket.ConfigVars.delete(opts[:target].project_id, input.key),
         do: {:ok, Schemas.view(var, %{}), %{key: [var.key, nil]}}
  end
end

defmodule Ket.Ops.ConfigVars.SetValue do
  @moduledoc "Op `config_vars.set_value` (03 §11, §18)."
  alias Ket.Ops.ConfigVars.{ConfigVar, Schemas}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ConfigVarsSetValueInput",
      type: :object,
      properties: %{
        env_id: Schemas.env_id(),
        key: Schemas.key(),
        value: Schemas.value("a value of the var's type (≤ 16 KiB of JSON)")
      },
      required: [:env_id, :key, :value],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "config_vars.set_value",
    summary: "Set a config var in an environment",
    description: """
    Sets the config var's value in one environment (replacing any earlier value there). The value must be of the
    var's type. Scripts of that environment see it on their next invocation: the cached config is dropped on every
    node after commit. Other environments keep theirs (or the default).
    """,
    permission: "config:write",
    scope: :environment,
    input: Input,
    output: ConfigVar,
    http: {:put, "/api/v1/environments/:env_id/config_vars/:key"},
    risk: :write,
    toolset: :scripts,
    confirm: :production,
    undo: {:inverse, "config_vars.unset_value"},
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id, key: "maxFreeUserDiscount", value: 25},
        output: Schemas.example(),
        note: "production allows 25 %"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]

    with {:ok, var, info} <-
           Ket.ConfigVars.set_value(
             t.project_id,
             input.key,
             t.env_id,
             input.value,
             Schemas.by(actor)
           ) do
      {:ok, Schemas.view(var), %{key: [nil, var.key], value: [info.old, info.new]}}
    end
  end
end

defmodule Ket.Ops.ConfigVars.UnsetValue do
  @moduledoc "Op `config_vars.unset_value` (03 §11)."
  alias Ket.Ops.ConfigVars.{ConfigVar, Schemas}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ConfigVarsUnsetValueInput",
      type: :object,
      properties: %{env_id: Schemas.env_id(), key: Schemas.key()},
      required: [:env_id, :key],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "config_vars.unset_value",
    summary: "Remove a config var's value in an environment",
    description: """
    Removes the config var's value in one environment, so scripts there see the default again (or null without
    one). The var and other environments' values stay.
    """,
    permission: "config:write",
    scope: :environment,
    input: Input,
    output: ConfigVar,
    http: {:delete, "/api/v1/environments/:env_id/config_vars/:key"},
    risk: :write,
    toolset: :scripts,
    confirm: :production,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id, key: "maxFreeUserDiscount"},
        output: Schemas.example(%{values: []}),
        note: "back to the default"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    t = opts[:target]

    with {:ok, var, old} <- Ket.ConfigVars.unset_value(t.project_id, input.key, t.env_id),
         do: {:ok, Schemas.view(var), %{key: [nil, var.key], value: [old, nil]}}
  end
end

defmodule Ket.Ops.ConfigVars.Resolve do
  @moduledoc "Op `config_vars.resolve`: one environment's config as scripts see it (03 §4.1 `config`, §5.4)."
  alias Ket.Ops.ConfigVars.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ConfigVarsResolveInput",
      type: :object,
      properties: %{env_id: Schemas.env_id()},
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ConfigVarsResolveOutput",
      type: :object,
      properties: %{
        v: %Schema{type: :integer, description: "the environment's config_version"},
        vars: %Schema{
          type: :object,
          additionalProperties: Schemas.value("value"),
          description: "`ctx.config`: each key's environment value, else its default, else null"
        },
        clients: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "the project's client slugs (`ctx.clients`)"
        }
      }
    })
  end

  use Ket.Op,
    name: "config_vars.resolve",
    summary: "Resolve an environment's config",
    description: """
    The config scripts of this environment see right now (`ctx.config`): every var's value in the environment,
    else its default, else null, with `v` (the environment's config_version) and the project's client slugs.
    The app-API form of the bridge op config.get.
    """,
    permission: "config:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/config"},
    risk: :read,
    toolset: :scripts,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id},
        output: %{v: 42, vars: %{maxFreeUserDiscount: 25, alertsChannel: nil}, clients: ["web"]},
        note: "production's config"
      }
    ]

  @impl true
  def run(_actor, _input, opts) do
    snap = Ket.ConfigVars.load(opts[:target].env_id)
    {:ok, Map.take(snap, [:v, :vars, :clients])}
  end
end
