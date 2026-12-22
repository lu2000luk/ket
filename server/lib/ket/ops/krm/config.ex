defmodule Ket.Ops.Krm.ConfigGet do
  @moduledoc "Op `krm_config.get` (26 §5.2)."
  alias Ket.Ops.Krm.{ConfigView, Schemas}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.Schemas
    OpenApiSpex.schema(Schemas.in_monitor("KrmConfigGetInput"))
  end

  use Ket.Op,
    name: "krm_config.get",
    summary: "Get a KRM monitor's configuration with sources",
    description: """
    A KRM monitor's (`krm_` id or name) configuration: config is what the agent receives (built-in defaults < env
    defaults (krm_settings) < its profiles in order < the monitor's own overrides); effective adds the agent's
    krm.toml [overrides] that applied; sources names the level each leaf key came from (default, env,
    profile:<krp_>, monitor, local); local lists applied local keys and ignored ones with the reason (server_set:
    a level above defaults set it, locked, invalid). Also the current version, the applied one, and config_error.
    """,
    permission: "monitors:read",
    scope: :environment,
    input: Input,
    output: ConfigView,
    http: {:get, "/api/v1/environments/:env_id/krm-monitors/:monitor/config"},
    risk: :read,
    toolset: :monitors,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id, monitor: "web-1"},
        output: Schemas.config_example(),
        note: "a locked local override"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, m} <- Ket.Krm.get_monitor(opts[:target], input.monitor),
         do: {:ok, Schemas.config_view(Ket.Krm.config_view(m))}
  end
end

defmodule Ket.Ops.Krm.ConfigUpdate do
  @moduledoc "Op `krm_config.update` (26 §5.2)."
  alias Ket.Ops.Krm.{ConfigView, Schemas, VaultRefs}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.Schemas

    OpenApiSpex.schema(
      Schemas.in_monitor("KrmConfigUpdateInput", %{
        overrides: Schemas.json("replaces the monitor's own partial config"),
        patch:
          Schemas.json(
            "deep-merged into the monitor's own partial config; a null value removes that key"
          ),
        summary: %Schema{
          type: :string,
          maxLength: 500,
          description: "the change, as shown in the history"
        }
      })
    )
  end

  use Ket.Op,
    name: "krm_config.update",
    summary: "Change a KRM monitor's own config overrides",
    description: """
    Changes a KRM monitor's (`krm_` id or name) own overrides, the top server level: overrides replaces them,
    patch deep-merges (null removes a key), e.g. {"collectors": {"cpu": {"interval": "5s"}}, "lock": ["retention"]}.
    Validated against krm_config.schema and the resolved config's rules (flush 1s..10m, labels ≤ 32, …); invalid
    changes answer invalid_input with details.errors [{path, message}]. A changed config is pushed as a new version
    and reaches the agent within about a second; see krm_config.versions, krm_config.diff, krm_config.rollback.
    A value vault:<secret name> is replaced by that secret for the agent: adding one, or changing where a target with
    one connects, needs secrets:reveal (never a model).
    """,
    permission: "monitors:write",
    scope: :environment,
    input: Input,
    output: ConfigView,
    http: {:patch, "/api/v1/environments/:env_id/krm-monitors/:monitor/config"},
    risk: :write,
    toolset: :monitors,
    examples: [
      %{
        input: %{
          env_id: Schemas.ids().env_id,
          monitor: "web-1",
          patch: %{"flush_interval" => "10s"},
          summary: "flush every 10 s"
        },
        output: Schemas.config_example(),
        note: "one key"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    attrs = Map.take(Ket.Op.params(input), [:overrides, :patch])

    with {:ok, m} <- Ket.Krm.get_monitor(opts[:target], input.monitor),
         old = m,
         seen = VaultRefs.seen(opts[:target], [m.id]),
         {:ok, m} <- Ket.Krm.update_config(m, attrs, actor.id, input.summary),
         :ok <- VaultRefs.allowed(actor, opts[:target], [m.id], seen),
         do: changed(old, m)
  end

  @doc false
  # the output and audit diff of a config change
  def changed(old, m) do
    view = Ket.Krm.config_view(m)

    {:ok, Schemas.config_view(view),
     Map.merge(
       %{config_version: [old.config_version, m.config_version]},
       Ket.Krm.opt_ins_changed(Ket.Krm.resolve(old).config, view.config)
     )}
  end
end

defmodule Ket.Ops.Krm.ConfigValidate do
  @moduledoc "Op `krm_config.validate` (26 §5.2)."
  alias Ket.Ops.Krm.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.Schemas

    OpenApiSpex.schema(
      Schemas.input(
        "KrmConfigValidateInput",
        %{
          config: Schemas.json("a partial config: a profile, monitor overrides or env defaults"),
          monitor: %Schema{
            type: :string,
            description:
              "also resolve it as this monitor's overrides (`krm_` id or name) and check the result"
          }
        },
        [:config]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.Schemas

    OpenApiSpex.schema(%{
      title: "KrmConfigValidateOutput",
      type: :object,
      properties: %{
        valid: %Schema{type: :boolean},
        problems: Schemas.problems(),
        effective: %Schema{
          type: :object,
          nullable: true,
          description: "with monitor: the resolved config it would get"
        }
      }
    })
  end

  use Ket.Op,
    name: "krm_config.validate",
    summary: "Validate a KRM config",
    description: """
    Checks a partial KRM config against krm_config.schema without saving it: unknown keys, types, durations
    ("100ms", "10s", "5m", "1h" or integer ms), ranges and the rules the agent enforces. With monitor, also
    resolves it as that monitor's overrides (its profiles and env defaults as they are now) and checks the result,
    returning the resolved config as effective. problems lists {path, message}.
    """,
    permission: "monitors:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/krm-config/validate"},
    risk: :read,
    toolset: :monitors,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id, config: %{"flush_interval" => "0s"}},
        output: %{
          valid: false,
          problems: [%{path: "flush_interval", message: "must be between 1s and 10m"}],
          effective: nil
        },
        note: "a flush interval out of range"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    target = opts[:target]

    with {:ok, m} <- monitor(target, input.monitor) do
      {problems, effective} = Ket.Krm.validate(Ket.Krm.settings(target.env), input.config, m)
      {:ok, %{valid: problems == [], problems: problems, effective: effective}}
    end
  end

  defp monitor(_target, nil), do: {:ok, nil}
  defp monitor(target, ref), do: Ket.Krm.get_monitor(target, ref)
end

defmodule Ket.Ops.Krm.ConfigVersions do
  @moduledoc "Op `krm_config.versions` (26 §5.2)."
  alias Ket.Ops.Krm.Schemas
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.Schemas
    OpenApiSpex.schema(Schemas.in_monitor("KrmConfigVersionsInput", Page.input()))
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.VersionView

    OpenApiSpex.schema(%{
      title: "KrmConfigVersionsOutput",
      type: :object,
      properties: %{versions: %Schema{type: :array, items: VersionView}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "krm_config.versions",
    summary: "List a KRM monitor's config versions",
    description: """
    The config history of a KRM monitor (`krm_` id or name), newest first, paged with limit/after: version number,
    sha256 of the resolved config, the change summary, author, and the agent's ack (acked_at, ack_ok, ack_error).
    At most the newest 200 are kept. Compare with krm_config.diff, restore with krm_config.rollback.
    """,
    permission: "monitors:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/krm-monitors/:monitor/config/versions"},
    risk: :read,
    toolset: :monitors,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id, monitor: "web-1", limit: 1},
        output: %{versions: [Schemas.version_example()], next: "WyIzIl0"},
        note: "the newest version"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, m} <- Ket.Krm.get_monitor(opts[:target], input.monitor),
         {:ok, {rows, next}} <- Ket.Krm.versions(m, Page.opts(input)),
         do: {:ok, %{versions: Enum.map(rows, &Schemas.version/1), next: next}}
  end
end

defmodule Ket.Ops.Krm.ConfigDiff do
  @moduledoc "Op `krm_config.diff` (26 §5.2)."
  alias Ket.Ops.Krm.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.Schemas

    OpenApiSpex.schema(
      Schemas.in_monitor("KrmConfigDiffInput", %{
        from: %Schema{
          type: :string,
          description:
            "a version (`krv_` id or number); default: the applied one, else the previous"
        },
        to: %Schema{type: :string, description: "a version; default the current one"}
      })
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.VersionView

    OpenApiSpex.schema(%{
      title: "KrmConfigDiffOutput",
      type: :object,
      properties: %{
        from: VersionView,
        to: VersionView,
        changes: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              path: %Schema{type: :string, description: "dotted key path"},
              op: %Schema{type: :string, enum: ~w(added removed changed)},
              from: %Schema{description: "the old value"},
              to: %Schema{description: "the new value"}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "krm_config.diff",
    summary: "Diff two config versions of a KRM monitor",
    description: """
    The changed leaf keys between two config versions of a KRM monitor (`krm_` id or name): each with its dotted
    path, op (added, removed, changed) and the old and new values. Defaults: to = the current version, from = the
    version the agent applied (when different), else the previous one.
    """,
    permission: "monitors:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/krm-monitors/:monitor/config/diff"},
    risk: :read,
    toolset: :monitors,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id, monitor: "web-1", from: "2", to: "3"},
        output: %{
          from: Schemas.version_example(%{id: "krv_01h455vb4pex5vsknk084sn03r", version: 2}),
          to: Schemas.version_example(),
          changes: [%{path: "collectors.disk.interval", op: "changed", from: "30s", to: "60s"}]
        },
        note: "one re-timed collector"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, m} <- Ket.Krm.get_monitor(opts[:target], input.monitor),
         {:ok, d} <- Ket.Krm.diff(m, input.from, input.to),
         do:
           {:ok, %{from: Schemas.version(d.from), to: Schemas.version(d.to), changes: d.changes}}
  end
end

defmodule Ket.Ops.Krm.ConfigRollback do
  @moduledoc "Op `krm_config.rollback` (26 §5.2)."
  alias Ket.Ops.Krm.{ConfigUpdate, ConfigView, Schemas, VaultRefs}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.Schemas

    OpenApiSpex.schema(
      Schemas.in_monitor(
        "KrmConfigRollbackInput",
        %{
          version: %Schema{
            type: :string,
            description: "the version to restore (`krv_` id or number)"
          }
        },
        [:version]
      )
    )
  end

  use Ket.Op,
    name: "krm_config.rollback",
    summary: "Roll a KRM monitor's config back to an earlier version",
    description: """
    Restores the monitor's own settings (overrides and profile order) of an earlier version (`krv_` id or number)
    and pushes the result as a new version; profiles and env defaults are read as they are now (a deleted profile
    is skipped). The agent receives it within about a second. Bringing back a vault: reference that is no longer in
    use needs secrets:reveal (never a model).
    """,
    permission: "monitors:write",
    scope: :environment,
    input: Input,
    output: ConfigView,
    http: {:post, "/api/v1/environments/:env_id/krm-monitors/:monitor/config/rollback"},
    risk: :write,
    toolset: :monitors,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id, monitor: "web-1", version: "2"},
        output: Schemas.config_example(),
        note: "undo the last change"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, m} <- Ket.Krm.get_monitor(opts[:target], input.monitor),
         old = m,
         seen = VaultRefs.seen(opts[:target], [m.id]),
         {:ok, m} <- Ket.Krm.rollback(m, input.version, actor.id),
         :ok <- VaultRefs.allowed(actor, opts[:target], [m.id], seen),
         do: ConfigUpdate.changed(old, m)
  end
end

defmodule Ket.Ops.Krm.ConfigSchema do
  @moduledoc "Op `krm_config.schema` (26 §5.3)."
  alias Ket.Krm.Config
  alias Ket.Ops.Krm.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.Schemas
    OpenApiSpex.schema(Schemas.input("KrmConfigSchemaInput", %{}))
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.Schemas

    OpenApiSpex.schema(%{
      title: "KrmConfigSchemaOutput",
      type: :object,
      properties: %{
        schema:
          Schemas.json(
            "the JSON Schema of a full monitor config (generated from the agent's types)"
          ),
        defaults: Schemas.json("the built-in defaults (level 1)"),
        version: %Schema{type: :string, description: "the KRM version the schema belongs to"}
      }
    })
  end

  use Ket.Op,
    name: "krm_config.schema",
    summary: "Get the KRM config JSON Schema",
    description: """
    The JSON Schema of a KRM monitor config, generated from the agent's own types and bundled with this Ket, with
    the built-in defaults: collectors (cpu, memory, disk, network, uptime, temperature, fds, runtimes, self;
    enabled, interval, deadline, filters, per-metric settings), runtimes (language runtimes to read), flush_interval, batching, compression, labels,
    drop_labels, rename_labels, retention, buffer, transport, max_series, agent and lock. Profiles, overrides and
    env defaults are partial configs of this shape.
    """,
    permission: "monitors:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/krm-config/schema"},
    risk: :read,
    toolset: :monitors,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id},
        output: %{
          schema: %{
            "$schema" => "http://json-schema.org/draft-07/schema#",
            "title" => "ServerConfig"
          },
          defaults: %{"flush_interval" => "10s", "max_series" => 20_000},
          version: "1.4.0"
        },
        note: "abridged"
      }
    ]

  @impl true
  def run(_actor, _input, _opts),
    do:
      {:ok,
       %{
         schema: Config.schema(),
         defaults: Config.defaults(),
         version: Ket.Krm.bundled_version()
       }}
end
