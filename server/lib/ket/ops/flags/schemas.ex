defmodule Ket.Ops.Flags.Definition do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Icon
  alias OpenApiSpex.Schema

  @fields [
    :id,
    :project_id,
    :key,
    :name,
    :description,
    :value_type,
    :variants,
    :value_schema,
    :enum_values,
    :lifecycle,
    :owner_member_id,
    :tags,
    :expires_on,
    :client_visible,
    :branch_scope,
    :branch_priority,
    :archived_at,
    :icon
  ]

  OpenApiSpex.schema(%{
    title: "FlagDefinition",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`flg_` id"},
      project_id: %Schema{type: :string},
      key: %Schema{type: :string},
      name: %Schema{type: :string},
      description: %Schema{type: :string, nullable: true},
      value_type: %Schema{
        type: :string,
        enum: ["boolean", "string", "number", "integer", "enum", "json", "branch"]
      },
      variants: %Schema{type: :array, items: %Schema{type: :object}},
      value_schema: %Schema{type: :object, nullable: true},
      enum_values: %Schema{type: :array, items: %Schema{type: :string}, nullable: true},
      lifecycle: %Schema{type: :string, enum: ["temporary", "permanent"]},
      owner_member_id: %Schema{type: :string, nullable: true},
      tags: %Schema{type: :array, items: %Schema{type: :string}},
      expires_on: %Schema{type: :string, format: :date, nullable: true},
      client_visible: %Schema{type: :boolean},
      branch_scope: %Schema{type: :array, items: %Schema{type: :string}, nullable: true},
      branch_priority: %Schema{type: :integer, nullable: true},
      archived_at: %Schema{type: :string, format: :"date-time", nullable: true},
      icon: Icon.schema(),
      created_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @doc false
  def render(f),
    do:
      f |> Map.take(@fields) |> Map.merge(%{created_at: f.inserted_at, updated_at: f.updated_at})

  @doc false
  # input properties of create (with value_type) and update_definition
  def properties do
    %{
      key: %Schema{
        type: :string,
        description: "What SDKs use: `[a-z0-9][a-z0-9_.-]{0,99}`, unique in the project"
      },
      name: %Schema{type: :string, maxLength: 200},
      description: %Schema{type: :string, maxLength: 1000},
      variants: %Schema{
        type: :array,
        maxItems: 20,
        description: "1..20 variants; the first is the default off variant",
        items: %Schema{
          type: :object,
          properties: %{
            key: %Schema{type: :string, description: "`[A-Za-z0-9_.-]{1,64}`, unique"},
            value: %Schema{nullable: true, description: "a value of the flag's value_type"},
            name: %Schema{type: :string},
            description: %Schema{type: :string}
          },
          required: [:key, :value],
          additionalProperties: false
        }
      },
      value_schema: %Schema{type: :object, description: "json flags: JSON Schema (stored)"},
      enum_values: %Schema{
        type: :array,
        items: %Schema{type: :string},
        description: "enum flags: ordered members, 1..50, `[A-Za-z0-9_.-]{1,64}`, unique"
      },
      lifecycle: %Schema{type: :string, enum: ["temporary", "permanent"]},
      owner_member_id: %Schema{type: :string, description: "`mem_` id"},
      tags: %Schema{type: :array, maxItems: 20, items: %Schema{type: :string}},
      expires_on: %Schema{type: :string, format: :date},
      client_visible: %Schema{type: :boolean, description: "may be served to pk (client) SDKs"},
      branch_scope: %Schema{
        type: :array,
        maxItems: 50,
        items: %Schema{type: :string},
        description:
          "branch flags: the scripts/hooks routed, `<script-glob>` or `<script-glob>#<hook-glob>` (glob `*`)"
      },
      branch_priority: %Schema{
        type: :integer,
        minimum: 0,
        maximum: 1_000_000,
        description:
          "branch flags: unique in the project; the lower wins among equally specific scopes"
      }
    }
  end

  @doc false
  def key_property, do: %Schema{type: :string, description: "Flag key"}

  @doc false
  # another environment an Op reads (copy source, diff/preview against it): same project, flags:read on it
  def can_read(actor, target, env_id, key) do
    # the flag key, so a key grant's match.flag covers the check (a keyless check fails closed)
    resource = %{
      org_id: target.org_id,
      project_id: target.project_id,
      env_id: env_id,
      key: {"flag", key}
    }

    if is_binary(env_id) and Ket.Authz.can?(actor, "flags:read", resource),
      do: :ok,
      else: {:error, Ket.Error.new(:not_found, "environment not found")}
  end

  @doc false
  # audit changes: {field => [old, new]} for the fields that changed
  def diff(old, new, fields) do
    for f <- fields,
        Map.get(old, f) != Map.get(new, f),
        into: %{},
        do: {f, [Map.get(old, f), Map.get(new, f)]}
  end
end

defmodule Ket.Ops.Flags.EnvFlag do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Flags.Store
  alias Ket.Ops.Flags.Definition
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "EnvFlag",
    type: :object,
    description:
      "A flag's definition plus its state in one environment (`id` = flag id); field names follow 05 §2.1",
    properties:
      Map.merge(Map.drop(Definition.schema().properties, [:created_at]), %{
        env_id: %Schema{type: :string},
        version: %Schema{type: :integer, description: "state version, bumped on every change"},
        enabled: %Schema{
          type: :boolean,
          description: "false = kill switch: off_variant is served"
        },
        off_variant: %Schema{type: :string},
        default_serve: %Schema{type: :object},
        rules: %Schema{
          type: :array,
          items: %Schema{type: :object},
          description:
            "with `expr` (KEX) and compiled `kir` (KIR), `locality`, `regex`, `cohorts`"
        },
        targets: %Schema{type: :object},
        prerequisites: %Schema{type: :array, items: %Schema{type: :object}},
        bucket_by: %Schema{type: :string},
        track_exposures: %Schema{type: :boolean},
        hook_enabled: %Schema{type: :boolean},
        allow_user_overrides: %Schema{type: :boolean},
        allow_script_control: %Schema{type: :boolean},
        locality: %Schema{type: :string, enum: ["local", "server"]},
        updated_by: %Schema{type: :string, nullable: true},
        lifecycle_status: %Schema{
          type: :string,
          nullable: true,
          description:
            "flags.list / flags.get: the status of the last daily lifecycle check (new, active, launched, " <>
              "inactive, expired, stale; archived once archived), null before the first (05 §7.2)"
        }
      })
  })

  @doc false
  def render(e), do: e |> Map.from_struct() |> Map.drop([:salt])

  @doc false
  # `Ket.Op.approval_base/2` of the flag state Ops: the state version the change was requested against
  def approval_base(env_id, key) do
    case Store.get(env_id, key) do
      {:ok, f} -> %{flag: key, version: f.version}
      _ -> nil
    end
  end

  @doc false
  # the flag's stored lifecycle badge (`Ket.Flags.Lifecycle.statuses/1`)
  def render(e, statuses), do: e |> render() |> Map.put(:lifecycle_status, statuses[e.id])

  @doc false
  def state_properties do
    %{
      off_variant: %Schema{type: :string, description: "variant served when disabled"},
      default_serve: %Schema{
        type: :object,
        description:
          "`{\"variant\": k}` or `{\"rollout\": 0..100000, \"split\": [[k, weight], ...]}` (weights sum to 100000)"
      },
      rules: %Schema{
        type: :array,
        maxItems: 100,
        description:
          "In order: `{id?, expr: KEX, serve: k}`, `{id?, expr, rollout?, split, salt?}` or a behavior policy " <>
            "`{id?, expr, policy: {id: pol_ id or key, fallback: k}}` (05 §8.6.4); name/description optional",
        items: %Schema{type: :object}
      },
      targets: %Schema{
        type: :object,
        description: "`{variant: [unit ids]}`, at most 1000 ids in total"
      },
      prerequisites: %Schema{
        type: :array,
        maxItems: 10,
        description: "`[{flag: key, variants: [k, ...]}]`; no cycles, depth ≤ 5",
        items: %Schema{type: :object}
      },
      bucket_by: %Schema{
        type: :string,
        description: "`user` (default), `anonymous`, `usr` or `attr:<context path>`"
      },
      track_exposures: %Schema{type: :boolean},
      hook_enabled: %Schema{type: :boolean, description: "run the flags.evaluate:<key> hook"},
      allow_user_overrides: %Schema{type: :boolean},
      allow_script_control: %Schema{type: :boolean}
    }
  end
end
