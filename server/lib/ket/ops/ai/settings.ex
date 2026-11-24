defmodule Ket.Ops.AI.Settings do
  @moduledoc false
  require OpenApiSpex
  alias Ket.AI.{Media, Settings, Videos}
  alias OpenApiSpex.Schema

  @pattern %Schema{
    type: :object,
    properties: %{
      name: %Schema{
        type: :string,
        pattern: "^[A-Z][A-Z0-9_]{0,23}$",
        description: "placeholder label"
      },
      pattern: %Schema{
        type: :string,
        minLength: 1,
        maxLength: 200,
        description: "PCRE, no lookaround"
      }
    },
    required: [:pattern]
  }

  @doc false
  def pattern_schema, do: @pattern

  OpenApiSpex.schema(%{
    title: "AiSettings",
    type: :object,
    description: "an environment's AI logging settings (04 §12)",
    properties: %{
      env_id: %Schema{type: :string},
      log_level: %Schema{type: :string, enum: ["none", "metadata", "full"]},
      body_retention_days: %Schema{type: :integer},
      redact_patterns: %Schema{type: :array, items: @pattern},
      drain_max_ms: %Schema{
        type: :integer,
        nullable: true,
        description:
          "longest a drain runs after the client left (ms); null = the node default (300 s)"
      },
      store_media: %Schema{
        type: :boolean,
        description: "store generated media outputs (04 §24.8)"
      },
      media_retention_days: %Schema{type: :integer, description: "stored media TTL (default 30)"},
      media_max_bytes: %Schema{type: :integer, description: "largest media object stored (bytes)"},
      files_retention_days: %Schema{
        type: :integer,
        nullable: true,
        description: "AI files TTL (§25.6); null = kept until deleted"
      },
      video_job_ttl_min: %Schema{type: :integer, description: "video job TTL (default 120)"}
    }
  })

  @doc false
  def view(env) do
    s = Settings.effective(env.settings)
    media = Media.settings(env.settings)

    %{
      env_id: env.id,
      log_level: s["log_level"],
      body_retention_days: s["body_retention_days"],
      redact_patterns:
        Enum.map(s["redact_patterns"], &%{name: &1["name"], pattern: &1["pattern"]}),
      drain_max_ms:
        case env.settings do
          %{"ai" => %{"drain_max_ms" => ms}} when is_integer(ms) and ms > 0 -> ms
          _ -> nil
        end,
      store_media: media.store,
      media_retention_days: media.retention_days,
      media_max_bytes: media.max_bytes,
      files_retention_days:
        case env.settings do
          %{"ai" => %{"files_retention_days" => d}} when is_integer(d) and d in 1..3650 -> d
          _ -> nil
        end,
      video_job_ttl_min: Videos.ttl_min(env.settings)
    }
  end

  @doc false
  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          log_level: "metadata",
          body_retention_days: 30,
          redact_patterns: [],
          drain_max_ms: nil,
          store_media: false,
          media_retention_days: 30,
          media_max_bytes: 536_870_912,
          files_retention_days: nil,
          video_job_ttl_min: 120
        },
        extra
      )
end

defmodule Ket.Ops.AI.Settings.Get do
  @moduledoc "Op `ai_settings.get` (04 §12, §18.1)."
  alias Ket.Ops.AI.Settings
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiSettingsGetInput",
      type: :object,
      properties: %{env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}},
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_settings.get",
    summary: "Read an environment's AI logging settings",
    description: """
    Reads the environment's AI proxy logging settings: log_level (none keeps only spend counters, metadata stores
    one row per request, full also stores the redacted request and response bodies; default metadata),
    body_retention_days (default 30) and the custom redaction patterns applied to stored bodies on top of the
    built-in detectors (email, phone, card, IBAN, SSN, IP, secrets); and drain_max_ms, the longest a `drain`
    client-abort policy keeps reading after the client left (null = the node default, 300 s).
    """,
    permission: "ai:read",
    scope: :environment,
    input: Input,
    output: Settings,
    http: {:get, "/api/v1/environments/:env_id/ai/settings"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: Settings.example(),
        note: "the defaults"
      }
    ]

  @impl true
  def run(_actor, _input, opts), do: {:ok, Settings.view(opts[:target].env)}
end

defmodule Ket.Ops.AI.Settings.Update do
  @moduledoc "Op `ai_settings.update` (04 §12, §18.1)."
  alias Ket.Ops.AI.Settings
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiSettingsUpdateInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        log_level: %Schema{type: :string, enum: ["none", "metadata", "full"]},
        body_retention_days: %Schema{type: :integer, minimum: 1, maximum: 3650},
        redact_patterns: %Schema{type: :array, maxItems: 20, items: Settings.pattern_schema()},
        drain_max_ms: %Schema{
          type: :integer,
          minimum: 0,
          maximum: 3_600_000,
          description: "1..3600000 ms; 0 restores the node default"
        },
        store_media: %Schema{type: :boolean},
        media_retention_days: %Schema{type: :integer, minimum: 1, maximum: 3650},
        media_max_bytes: %Schema{type: :integer, minimum: 1, maximum: 5_368_709_120},
        files_retention_days: %Schema{
          type: :integer,
          minimum: 0,
          maximum: 3650,
          description: "1..3650 days; 0 keeps files until deleted"
        },
        video_job_ttl_min: %Schema{type: :integer, minimum: 1, maximum: 10_080}
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_settings.update",
    summary: "Change an environment's AI logging settings",
    description: """
    Changes the environment's AI proxy logging settings; omitted fields are kept. log_level is the default for
    every request: none (counters only), metadata (request rows) or full (rows plus redacted bodies). Callers may
    still override it per request (ket-log header, scripts) and an end user's opt-out always caps it at metadata.
    body_retention_days is 1..3650. redact_patterns (at most 20, each {name, pattern}, no backreferences or
    lookaround) replace the custom detectors. drain_max_ms (1..3600000 ms, 0 restores the node default of 300 s) is
    how long a `drain` client-abort policy keeps reading the upstream after the client left before it is cut
    (abort_action drain_cut). Media: store_media, media_retention_days, media_max_bytes; files_retention_days (0 =
    keep until deleted); video_job_ttl_min (1..10080). Proxy nodes apply the change within seconds.
    """,
    permission: "ai:admin",
    scope: :environment,
    input: Input,
    output: Settings,
    http: {:patch, "/api/v1/environments/:env_id/ai/settings"},
    risk: :write,
    toolset: :ai,
    confirm: :production,
    idempotent: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", log_level: "full"},
        output: Settings.example(%{log_level: "full"}),
        note: "store redacted bodies"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    # re-read under lock: `settings` is rewritten whole, a stale copy would revert a concurrent change
    env = Ket.Tenancy.lock_environment(opts[:target].env)
    # keep stored keys the logging settings do not own (drain_max_ms)
    old =
      Map.merge(Map.get(env.settings || %{}, "ai", %{}), Ket.AI.Settings.effective(env.settings))

    params = Ket.Op.params(input)

    with {:ok, patterns} <- patterns(params, old) do
      new =
        old
        |> put(params, :log_level)
        |> put(params, :body_retention_days)
        |> Map.put("redact_patterns", patterns)
        |> drain_max_ms(params)
        |> put(params, :store_media)
        |> put(params, :media_retention_days)
        |> put(params, :media_max_bytes)
        |> put(params, :video_job_ttl_min)
        |> files_retention(params)

      with {:ok, env} <-
             Ket.Tenancy.update_environment(env, %{
               settings: Map.put(env.settings || %{}, "ai", new)
             }) do
        Ket.AI.Settings.changed(env.id)
        {:ok, Settings.view(env), %{ai: [old, new]}}
      end
    end
  end

  defp patterns(params, old) do
    case Map.fetch(params, :redact_patterns) do
      {:ok, list} ->
        list
        |> Enum.map(&string_keys/1)
        |> Ket.AI.Settings.validate_patterns()

      :error ->
        {:ok, old["redact_patterns"]}
    end
  end

  defp string_keys(p), do: Map.new(p, fn {k, v} -> {to_string(k), v} end)

  defp drain_max_ms(acc, params) do
    case Map.fetch(params, :drain_max_ms) do
      {:ok, 0} -> Map.delete(acc, "drain_max_ms")
      {:ok, ms} -> Map.put(acc, "drain_max_ms", ms)
      :error -> acc
    end
  end

  defp files_retention(acc, params) do
    case Map.fetch(params, :files_retention_days) do
      {:ok, 0} -> Map.delete(acc, "files_retention_days")
      {:ok, d} -> Map.put(acc, "files_retention_days", d)
      :error -> acc
    end
  end

  defp put(acc, params, key) do
    case Map.fetch(params, key) do
      {:ok, v} -> Map.put(acc, Atom.to_string(key), v)
      :error -> acc
    end
  end
end
