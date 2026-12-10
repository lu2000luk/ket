defmodule Ket.Ops.Ingest.Settings do
  @moduledoc false
  # the ingest settings shared by `ingest.get_settings` and `ingest.update_settings` (02 §3.4, §3.5, §6.2, §6.3, §13)

  require OpenApiSpex
  alias Ket.Ingest.EnvConfig
  alias OpenApiSpex.Schema

  @names %Schema{
    type: :array,
    maxItems: 1000,
    items: %Schema{type: :string, minLength: 1, maxLength: 200}
  }

  def names, do: @names

  def key_settings,
    do: %Schema{
      type: :object,
      description: "key id (`key_...`) => its settings; replaces the whole map",
      additionalProperties: %Schema{
        type: :object,
        properties: %{
          allowed_origins: %Schema{
            type: :array,
            maxItems: 50,
            items: %Schema{type: :string, minLength: 1, maxLength: 253},
            description:
              "publishable keys: browser origins (`https://app.example.com`, `https://*.example.com`, `*`)"
          },
          rate: %Schema{type: :integer, minimum: 1, maximum: 1_000_000, description: "events/s"},
          burst: %Schema{type: :integer, minimum: 1, maximum: 10_000_000}
        },
        additionalProperties: false
      }
    }

  def primary_source,
    do: %Schema{
      type: :string,
      maxLength: 64,
      pattern: "^(sdk|all|import:[a-z][a-z0-9_]{0,31}|int_[0-9a-z]{26})$",
      description:
        "what insights and web analytics count by default when imports run: sdk, all, " <>
          "import:<kind> or one import integration `int_...`"
    }

  def pii_props,
    do: %Schema{
      type: :object,
      description:
        "property key => hash | drop; replaces the env's map (project PII tags still apply)",
      additionalProperties: %Schema{type: :string, enum: ["hash", "drop"]}
    }

  OpenApiSpex.schema(%{
    title: "IngestSettings",
    type: :object,
    properties: %{
      store_ip: %Schema{type: :string, enum: ["none", "full", "truncated"]},
      bot_policy: %Schema{type: :string, enum: ["tag", "drop"]},
      blocked_events: @names,
      event_allowlist: %{@names | nullable: true},
      property_allowlist: %{@names | nullable: true},
      pii_props: %Schema{type: :object, additionalProperties: %Schema{type: :string}},
      strict_schema: %Schema{type: :boolean},
      key_settings: %Schema{type: :object, additionalProperties: %Schema{type: :object}},
      primary_source: %Schema{type: :string}
    }
  })

  @doc false
  def view(env), do: EnvConfig.settings(env.settings)
end

defmodule Ket.Ops.Ingest.GetSettings do
  @moduledoc "Op `ingest.get_settings` (02 §13)."

  alias Ket.Ops.Ingest.Settings
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IngestGetSettingsInput",
      type: :object,
      properties: %{env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}},
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ingest.get_settings",
    summary: "Show an environment's ingest settings",
    description: """
    The ingest settings of an environment with their defaults: store_ip (none, full, truncated), bot_policy (tag,
    drop), the governance lists blocked_events, event_allowlist and property_allowlist (null: no allowlist),
    pii_props (key => hash or drop, on top of the project's PII-tagged properties), strict_schema, key_settings
    (per key: allowed_origins, rate, burst) and primary_source (what insights count by default when analytics
    imports run: sdk, all, import:<kind> or an import integration).
    """,
    permission: "events:read",
    scope: :environment,
    input: Input,
    output: Settings,
    http: {:get, "/api/v1/environments/:env_id/ingest/settings"},
    risk: :read,
    toolset: :events,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{
          store_ip: "none",
          bot_policy: "tag",
          blocked_events: [],
          event_allowlist: nil,
          property_allowlist: nil,
          pii_props: %{},
          strict_schema: false,
          key_settings: %{},
          primary_source: "sdk"
        },
        note: "current settings"
      }
    ]

  @impl true
  def run(_actor, _input, opts), do: {:ok, Settings.view(opts[:target].env)}
end

defmodule Ket.Ops.Ingest.UpdateSettings do
  @moduledoc "Op `ingest.update_settings` (02 §3.4, §3.5, §6.2, §6.3, §13)."

  alias Ket.Error
  alias Ket.Ingest.EnvConfig
  alias Ket.Ops.Ingest.Settings
  alias OpenApiSpex.Schema

  @fields ~w(store_ip bot_policy blocked_events event_allowlist property_allowlist pii_props strict_schema
    key_settings primary_source)a

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Ingest.Settings

    OpenApiSpex.schema(%{
      title: "IngestUpdateSettingsInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        store_ip: %Schema{type: :string, enum: ["none", "full", "truncated"]},
        bot_policy: %Schema{type: :string, enum: ["tag", "drop"]},
        blocked_events: Settings.names(),
        event_allowlist: Settings.names(),
        property_allowlist: Settings.names(),
        pii_props: Settings.pii_props(),
        strict_schema: %Schema{type: :boolean},
        key_settings: Settings.key_settings(),
        primary_source: Settings.primary_source()
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ingest.update_settings",
    summary: "Change an environment's ingest settings",
    description: """
    Changes how the edge treats an environment's events; omitted fields are kept, an empty allowlist removes it. store_ip: none (default), full or truncated (/24, /48). bot_policy: tag (default) or drop.
    blocked_events: names dropped at ingest. event_allowlist: when set, only these names and the $ built-ins are
    stored. property_allowlist: when set, other non-$ property keys are removed. pii_props: key => hash (HMAC-SHA256)
    or drop, in properties, set, set_once and promoted columns ($current_url also clears host, path, UTM and click
    ids). strict_schema: names neither verified (events.update_definition) nor
    built-in are stored marked $unverified. key_settings: per key id, allowed_origins (publishable keys: other
    browser origins get 403) and rate/burst (events/s), for keys of this environment; changing it needs keys:write.
    primary_source: what insights and web analytics count by default while analytics imports run (sdk
    default, all, import:<kind> or an import integration int_...; each insight can override it with source).
    Applies within seconds on every node; stored events are not rewritten.
    """,
    permission: "events:write",
    scope: :environment,
    input: Input,
    output: Settings,
    http: {:patch, "/api/v1/environments/:env_id/ingest/settings"},
    risk: :write,
    confirm: :production,
    toolset: :events,
    idempotent: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", pii_props: %{"email" => "hash"}},
        output: %{
          store_ip: "none",
          bot_policy: "tag",
          blocked_events: [],
          event_allowlist: nil,
          property_allowlist: nil,
          pii_props: %{"email" => "hash"},
          strict_schema: false,
          key_settings: %{},
          primary_source: "sdk"
        },
        note: "hash emails before they are stored"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    # re-read under lock: `settings` is rewritten whole
    env = Ket.Tenancy.lock_environment(opts[:target].env)
    given = input |> Ket.Op.params() |> Map.take(@fields)

    old = Settings.view(env)

    with {:ok, given} <- keys(given, env.id),
         :ok <- keys_permission(actor, given, env, opts[:target]),
         settings =
           Enum.reduce(given, env.settings || %{}, fn {k, v}, s ->
             put(s, Atom.to_string(k), v)
           end),
         {:ok, env} <- Ket.Tenancy.update_environment(env, %{settings: settings}) do
      EnvConfig.changed(env.id)
      new = Settings.view(env)
      {:ok, new, for({k, v} <- new, old[k] != v, into: %{}, do: {k, [old[k], v]})}
    end
  end

  # an empty allowlist would store nothing: it means "no allowlist"
  defp put(s, k, []) when k in ["event_allowlist", "property_allowlist"], do: Map.delete(s, k)
  defp put(s, k, v), do: Map.put(s, k, v)

  # per-key origins and rates are key management (keys:*, project admins); an unchanged echo is not a change
  defp keys_permission(actor, %{key_settings: ks}, env, target) do
    if ks == ((env.settings || %{})["key_settings"] || %{}) or
         Ket.Authz.can?(actor, "keys:write", target),
       do: :ok,
       else:
         {:error,
          Error.new(:forbidden, "missing permission keys:write", %{permission: "keys:write"})}
  end

  defp keys_permission(_actor, _given, _env, _target), do: :ok

  # key ids are `key_...` keys of this environment; their settings as string-keyed maps, rate without burst gets 5x
  defp keys(%{key_settings: ks} = given, env_id) when is_map(ks) do
    ids = for {k, _} <- ks, do: to_string(k)
    {ok, bad} = Enum.split_with(ids, &match?({:ok, _}, Ket.ID.decode(&1, "key")))
    bad = bad ++ Ket.Keys.foreign_ids(env_id, ok)

    if bad == [] do
      {:ok, %{given | key_settings: Map.new(ks, fn {k, v} -> {to_string(k), key(v)} end)}}
    else
      {:error,
       Error.new(:invalid_input, "invalid key ids", %{
         errors:
           for(
             k <- bad,
             do: %{path: "/key_settings/#{k}", message: "not a key of this environment"}
           )
       })}
    end
  end

  defp keys(given, _env_id), do: {:ok, given}

  defp key(v) do
    v = Map.new(v, fn {k, x} -> {to_string(k), x} end)
    for {k, x} <- v, k in ~w(allowed_origins rate burst), x != nil, into: %{}, do: {k, x}
  end
end
