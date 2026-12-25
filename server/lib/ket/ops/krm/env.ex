defmodule Ket.Ops.Krm.SettingsGet do
  @moduledoc "Op `krm_settings.get` (26 §5.2)."
  alias Ket.Ops.Krm.{Schemas, SettingsView}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.Schemas
    OpenApiSpex.schema(Schemas.input("KrmSettingsGetInput", %{}))
  end

  use Ket.Op,
    name: "krm_settings.get",
    summary: "Get an environment's KRM settings",
    description: """
    The environment's KRM settings: defaults (a partial monitor config every monitor of the env starts from:
    retention, flush interval, caps, collectors …), offline_after_s (null = 3 × a monitor's flush, at least 60 s),
    max_monitors (5000), max_profiles (50) and max_series_per_env (2,000,000, enforced at ingest).
    """,
    permission: "monitors:read",
    scope: :environment,
    input: Input,
    output: SettingsView,
    http: {:get, "/api/v1/environments/:env_id/krm-settings"},
    risk: :read,
    toolset: :monitors,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id},
        output: %{
          env_id: Schemas.ids().env_id,
          defaults: %{},
          offline_after_s: nil,
          max_monitors: 5000,
          max_profiles: 50,
          max_series_per_env: 2_000_000
        },
        note: "the defaults"
      }
    ]

  @impl true
  def run(_actor, _input, opts),
    do: {:ok, SettingsView.view(opts[:target].env_id, Ket.Krm.settings(opts[:target].env))}
end

defmodule Ket.Ops.Krm.SettingsUpdate do
  @moduledoc "Op `krm_settings.update` (26 §5.2)."
  alias Ket.Ops.Krm.{Schemas, SettingsView, VaultRefs}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.Schemas

    OpenApiSpex.schema(
      Schemas.input("KrmSettingsUpdateInput", %{
        defaults: Schemas.json("replaces the env's partial default config"),
        offline_after_s: %Schema{type: :integer, minimum: 30, maximum: 86_400, nullable: true},
        max_monitors: %Schema{type: :integer, minimum: 1, maximum: 100_000},
        max_profiles: %Schema{type: :integer, minimum: 1, maximum: 1000},
        max_series_per_env: %Schema{type: :integer, minimum: 1000, maximum: 100_000_000}
      })
    )
  end

  use Ket.Op,
    name: "krm_settings.update",
    summary: "Change an environment's KRM settings",
    description: """
    Changes the environment's KRM settings; omitted fields are kept, null clears offline_after_s. defaults replaces
    the env's partial default config (level 2, below profiles and monitor overrides), e.g.
    {"retention": {"raw": "48h"}, "flush_interval": "15s"}; every monitor whose resolved config changes gets a new
    version, pushed live, and the change is refused when one would turn invalid. Caps: max_monitors,
    max_profiles, max_series_per_env. Adding a vault:<secret name> reference to defaults, or changing where a target
    with one connects, needs secrets:reveal (never a model).
    """,
    permission: "monitors:admin",
    scope: :environment,
    input: Input,
    output: SettingsView,
    http: {:patch, "/api/v1/environments/:env_id/krm-settings"},
    risk: :write,
    toolset: :monitors,
    idempotent: true,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id, defaults: %{"flush_interval" => "15s"}},
        output: %{
          env_id: Schemas.ids().env_id,
          defaults: %{"flush_interval" => "15s"},
          offline_after_s: nil,
          max_monitors: 5000,
          max_profiles: 50,
          max_series_per_env: 2_000_000
        },
        note: "flush every 15 s env-wide"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    env = opts[:target].env
    old = Ket.Krm.settings(env)

    attrs =
      input
      |> Ket.Op.params()
      |> Map.merge(Ket.Op.nulls(opts, [:offline_after_s]))
      |> Map.drop([:env_id])
      |> Map.new(fn {k, v} -> {to_string(k), v} end)

    seen = VaultRefs.seen(opts[:target], :all)

    with {:ok, new} <- Ket.Krm.update_settings(env, attrs, actor.id),
         :ok <- VaultRefs.allowed(actor, opts[:target], :all, seen) do
      changes = for {k, v} <- attrs, old[k] != v, into: %{}, do: {k, [old[k], v]}
      {:ok, SettingsView.view(env.id, new), changes}
    end
  end
end

defmodule Ket.Ops.Krm.EnrollmentList do
  @moduledoc "Op `krm_enrollment.list` (26 §9.2)."
  alias Ket.Ops.Krm.Schemas
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.Schemas
    OpenApiSpex.schema(Schemas.input("KrmEnrollmentListInput", Page.input()))
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.EnrollmentView

    OpenApiSpex.schema(%{
      title: "KrmEnrollmentListOutput",
      type: :object,
      properties: %{keys: %Schema{type: :array, items: EnrollmentView}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "krm_enrollment.list",
    summary: "List KRM enrollment keys",
    description: """
    The environment's live KRM enrollment keys, newest first, paged with limit/after: name, name_pattern (the glob
    monitor names must match), the profiles and labels enrolled monitors get, max_uses and uses so far, ip_allow,
    expiry. Never the key itself.
    """,
    permission: "monitors:admin",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/krm-enrollment-keys"},
    risk: :read,
    toolset: :monitors,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id},
        output: %{keys: [Schemas.enrollment_example()], next: nil},
        note: "one fleet key"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {rows, next}} <- Ket.Krm.list_enrollment(opts[:target], Page.opts(input)),
         do: {:ok, %{keys: Enum.map(rows, &Schemas.enrollment/1), next: next}}
  end
end

defmodule Ket.Ops.Krm.EnrollmentCreate do
  @moduledoc "Op `krm_enrollment.create` (26 §9.2)."
  alias Ket.Ops.Krm.{EnrollmentView, Schemas, VaultRefs}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.Schemas

    OpenApiSpex.schema(
      Schemas.input(
        "KrmEnrollmentCreateInput",
        %{
          name: %Schema{type: :string, minLength: 1, maxLength: 200},
          description: %Schema{type: :string, maxLength: 2000},
          name_pattern: %Schema{
            type: :string,
            maxLength: 200,
            description: "glob for monitor names, default `*`"
          },
          profile_ids: %Schema{type: :array, items: %Schema{type: :string}, maxItems: 50},
          labels: Schemas.labels(),
          max_uses: %Schema{type: :integer, minimum: 1, description: "omitted: unlimited"},
          expires_at: %Schema{type: :string, format: :"date-time"},
          ip_allow: %Schema{
            type: :array,
            items: %Schema{type: :string},
            description: "CIDRs; enrolled tokens inherit it"
          }
        },
        [:name]
      )
    )
  end

  use Ket.Op,
    name: "krm_enrollment.create",
    summary: "Create a KRM enrollment key",
    description: """
    Creates an enrollment key for fleets (Ansible, the Helm DaemonSet) and returns it once. An agent whose hello
    carries it and a name matching name_pattern (glob, default `*`) creates its monitor (or adopts a pending one of
    that name) with profile_ids and labels, and receives that monitor's own `ket_krm_` token once; it then stops
    using the key. max_uses caps enrollments, expires_at and ip_allow limit the key. Humans only.
    """,
    permission: "monitors:admin",
    scope: :environment,
    input: Input,
    output: EnrollmentView,
    http: {:post, "/api/v1/environments/:env_id/krm-enrollment-keys"},
    risk: :write,
    toolset: :monitors,
    exposure: [:rest],
    secret_output: true,
    examples: [
      %{
        input: %{
          env_id: Schemas.ids().env_id,
          name: "web fleet",
          name_pattern: "web-*",
          profile_ids: [Schemas.ids().profile_id],
          labels: %{"role" => "web"},
          max_uses: 50
        },
        output:
          Map.put(
            Schemas.enrollment_example(%{uses: 0, expires_at: nil}),
            :token,
            "ket_krm_Zq81…"
          ),
        note: "a key for up to 50 web nodes"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    attrs = Ket.Op.params(input)
    refs = Ket.Krm.enrollment_secrets(opts[:target], attrs)

    with :ok <- VaultRefs.token_allowed(actor, opts[:target], refs),
         {:ok, token, key} <- Ket.Krm.create_enrollment(opts[:target], attrs, actor.id),
         do: {:ok, Map.put(Schemas.enrollment(key), :token, token), %{key: [nil, key.id]}}
  end
end

defmodule Ket.Ops.Krm.EnrollmentRevoke do
  @moduledoc "Op `krm_enrollment.revoke` (26 §9.2)."
  alias Ket.Ops.Krm.{EnrollmentView, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.Schemas

    OpenApiSpex.schema(
      Schemas.input(
        "KrmEnrollmentRevokeInput",
        %{key_id: %Schema{type: :string, description: "`key_...`"}},
        [:key_id]
      )
    )
  end

  use Ket.Op,
    name: "krm_enrollment.revoke",
    summary: "Revoke a KRM enrollment key",
    description: """
    Revokes an enrollment key on every node at once: no new monitor can enroll with it. Monitors it already
    enrolled keep their own tokens.
    """,
    permission: "monitors:admin",
    scope: :environment,
    input: Input,
    output: EnrollmentView,
    http: {:delete, "/api/v1/environments/:env_id/krm-enrollment-keys/:key_id"},
    risk: :destructive,
    toolset: :monitors,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id, key_id: Schemas.ids().key_id},
        output: Schemas.enrollment_example(%{revoked_at: "2026-12-09T10:00:00Z"}),
        note: "the rollout is done"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, key} <- Ket.Krm.revoke_enrollment(opts[:target], input.key_id),
         do: {:ok, Schemas.enrollment(key), %{revoked_at: [nil, key.revoked_at]}}
  end
end

defmodule Ket.Ops.Krm.RuntimesDetected do
  @moduledoc "Op `krm_runtimes.detected` (26 §6.1)."
  alias Ket.Ops.Krm.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.Schemas

    OpenApiSpex.schema(
      Schemas.input("KrmRuntimesDetectedInput", %{
        monitor: %Schema{type: :string, description: "only this monitor (`krm_` id or name)"}
      })
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.Schemas

    OpenApiSpex.schema(%{
      title: "KrmRuntimesDetectedOutput",
      type: :object,
      properties: %{
        runtimes: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              monitor_id: %Schema{type: :string},
              monitor: %Schema{type: :string, description: "the monitor's name"},
              runtime:
                Schemas.json(
                  "as the agent reported it: runtime, process.pid, exe, version, methods (how its runtime can be read)"
                )
            }
          }
        },
        total: %Schema{
          type: :integer,
          description:
            "how many were found; more than listed when a host runs too many for one report"
        }
      }
    })
  end

  use Ket.Op,
    name: "krm_runtimes.detected",
    summary: "List language runtimes KRM agents detected",
    description: """
    The language runtimes (java, node, python, beam, dotnet, go, ruby, php, bun, deno) the KRM agents of the
    environment detected on their hosts in their newest status report, optionally of one monitor (`krm_` id or
    name). Nothing is attached without configuration: add a runtimes[] target ({"name": "api", "runtime": "node",
    "match": {"exe": "/usr/bin/node"}}) to a profile or the monitor's overrides (krm_config.update) to collect its
    metrics. An agent lists about 500 at most, every program at least once; total counts all.
    """,
    permission: "monitors:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/krm-runtimes"},
    risk: :read,
    toolset: :monitors,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id},
        output: %{
          runtimes: [
            %{
              monitor_id: Schemas.ids().monitor_id,
              monitor: "web-1",
              runtime: %{
                "runtime" => "node",
                "process.pid" => 4121,
                "exe" => "/usr/bin/node",
                "version" => "24.2.0",
                "methods" => ["prometheus", "inspector"]
              }
            }
          ],
          total: 1
        },
        note: "one Node.js process"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    target = opts[:target]

    with {:ok, id} <- monitor_id(target, input.monitor) do
      {runtimes, total} = Ket.Krm.runtimes_detected([target.env_id], id)
      {:ok, %{runtimes: runtimes, total: total}}
    end
  end

  defp monitor_id(_target, nil), do: {:ok, nil}

  defp monitor_id(target, ref) do
    with {:ok, m} <- Ket.Krm.get_monitor(target, ref), do: {:ok, m.id}
  end
end
