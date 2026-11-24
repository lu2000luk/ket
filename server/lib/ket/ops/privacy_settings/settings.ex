defmodule Ket.Ops.PrivacySettings.Settings do
  @moduledoc "Output of the `privacy_settings.*` Ops: an env's IP, geo and user-agent handling (06 §5.4.1)."
  require OpenApiSpex
  alias Ket.Compliance.Privacy
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "PrivacySettings",
    type: :object,
    properties: %{
      env_id: %Schema{type: :string},
      ip_mode: %Schema{
        type: :string,
        enum: ["drop", "truncate", "full"],
        description: "drop: GeoIP then discard; truncate: /24 and /48 stored; full: stored"
      },
      geo_precision: %Schema{type: :string, enum: ["city", "region", "country", "none"]},
      ua_mode: %Schema{
        type: :string,
        enum: ["parsed", "full"],
        description:
          "parsed: browser/os/device only; full: the raw string also in properties.$user_agent"
      }
    }
  })

  @doc false
  def view(env) do
    v = Privacy.view(env.settings)

    %{
      env_id: env.id,
      ip_mode: v["ip_mode"],
      geo_precision: v["geo_precision"],
      ua_mode: v["ua_mode"]
    }
  end
end

defmodule Ket.Ops.PrivacySettings.Get do
  @moduledoc "Op `privacy_settings.get` (06 §5.4.1, §7)."

  alias Ket.Ops.PrivacySettings.Settings
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "PrivacySettingsGetInput",
      type: :object,
      properties: %{env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}},
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "privacy_settings.get",
    summary: "Read an environment's IP, geo and user-agent settings",
    description: """
    Reads how ingest treats end-user network data in an environment: ip_mode (drop = GeoIP lookup then discard, the
    default; truncate = IPv4 /24 and IPv6 /48 stored; full = stored), geo_precision (city, region, country or none)
    and ua_mode (parsed = browser, OS and device columns only; full = the raw user-agent string kept too).
    """,
    permission: "compliance:read",
    scope: :environment,
    input: Input,
    output: Settings,
    http: {:get, "/api/v1/environments/:env_id/privacy-settings"},
    risk: :read,
    toolset: :compliance,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          ip_mode: "drop",
          geo_precision: "city",
          ua_mode: "parsed"
        },
        note: "the defaults"
      }
    ]

  @impl true
  def run(_actor, _input, opts), do: {:ok, Settings.view(opts[:target].env)}
end

defmodule Ket.Ops.PrivacySettings.Update do
  @moduledoc "Op `privacy_settings.update` (06 §5.4.1, §7): always needs a human approval for agents."

  alias Ket.Compliance.Privacy
  alias Ket.Ingest.EnvConfig
  alias Ket.Ops.PrivacySettings.Settings
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "PrivacySettingsUpdateInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        ip_mode: %Schema{type: :string, enum: ["drop", "truncate", "full"]},
        geo_precision: %Schema{type: :string, enum: ["city", "region", "country", "none"]},
        ua_mode: %Schema{type: :string, enum: ["parsed", "full"]}
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "privacy_settings.update",
    summary: "Change an environment's IP, geo and user-agent settings",
    description: """
    Changes how ingest treats end-user network data; omitted fields are kept. ip_mode: drop (GeoIP lookup, then the
    address is discarded; the default), truncate (IPv4 /24, IPv6 /48 stored) or full (the address is stored: personal
    data, so it needs compliance:admin, a human confirmation and is audited). geo_precision: city, region, country or
    none (no GeoIP columns). ua_mode: parsed (browser, OS and device columns) or full (the raw user-agent string is
    kept in properties.$user_agent). Applies to events ingested after the change.
    """,
    permission: "compliance:admin",
    scope: :environment,
    input: Input,
    output: Settings,
    http: {:patch, "/api/v1/environments/:env_id/privacy-settings"},
    risk: :write,
    confirm: :always,
    toolset: :compliance,
    idempotent: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          ip_mode: "truncate",
          geo_precision: "country"
        },
        output: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          ip_mode: "truncate",
          geo_precision: "country",
          ua_mode: "parsed"
        },
        note: "keep a coarse location only"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    # re-read under lock: `settings` is rewritten whole
    env = Ket.Tenancy.lock_environment(opts[:target].env)
    old = Settings.view(env)

    changes =
      for {k, v} <- Ket.Op.params(input),
          k in [:ip_mode, :geo_precision, :ua_mode],
          v != nil,
          into: %{},
          do: {Atom.to_string(k), v}

    with {:ok, env} <-
           Ket.Tenancy.update_environment(env, %{settings: Privacy.put(env.settings, changes)}) do
      EnvConfig.changed(env.id)
      new = Settings.view(env)
      {:ok, new, for({k, v} <- new, old[k] != v, into: %{}, do: {k, [old[k], v]})}
    end
  end
end
