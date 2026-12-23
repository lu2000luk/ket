defmodule Ket.Ops.Obs.PushGuide do
  @moduledoc "Op `obs.push_guide` (21 §4.1, #397): the fan-out configuration that ships to a vendor and to Ket."
  alias Ket.{Actor, Authz, Error, Integrations, Keys}
  alias Ket.Integrations.{Kinds, Obs}
  alias Ket.Ops.Keys.Schemas, as: KeySchemas
  alias OpenApiSpex.Schema

  @placeholder "<KET_SECRET_KEY>"

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ObsPushGuideInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        integration: %Schema{
          type: :string,
          description: "an observability install (id or name): its URLs fill the vendor side"
        },
        kind: %Schema{
          type: :string,
          description:
            "an observability kind (integrations.kinds with a `matrix`: jaeger, zipkin, tempo, loki, prometheus, " <>
              "openobserve, signoz, uptrace, hyperdx, otel_clickhouse, elastic_apm, datadog, honeycomb, newrelic, axiom, " <>
              "grafana_cloud, dynatrace, betterstack), without an install"
        },
        signals: %Schema{
          type: :array,
          items: %Schema{type: :string, enum: ["traces", "logs", "metrics"]},
          description: "default: every signal the kind receives"
        },
        mint_key: %Schema{
          type: :boolean,
          description:
            "mint an ingest-only secret key (surfaces: sdk) for the guide instead of a placeholder; needs keys:write"
        }
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ObsPushGuideOutput",
      type: :object,
      properties: %{
        kind: %Schema{type: :string},
        signals: %Schema{type: :array, items: %Schema{type: :string}},
        endpoint: %Schema{type: :string, description: "the environment's OTLP/HTTP base URL"},
        collector: %Schema{type: :string, description: "OpenTelemetry Collector config (YAML)"},
        alloy: %Schema{type: :string, description: "Grafana Alloy config"},
        env: %Schema{
          type: :object,
          additionalProperties: %Schema{type: :string},
          description: "OTEL_EXPORTER_OTLP_* variables for SDK-level dual shipping"
        },
        vendor_exporter: %Schema{type: :string},
        notes: %Schema{type: :array, items: %Schema{type: :string}},
        key_id: %Schema{type: :string, nullable: true, description: "the minted key (mint_key)"},
        token: %Schema{
          type: :string,
          nullable: true,
          description: "the minted key's token, shown once"
        }
      }
    })
  end

  use Ket.Op,
    name: "obs.push_guide",
    summary: "Get the push guide of an observability kind",
    description: """
    Returns ready-to-paste configuration that sends the same traces, logs and metrics to a vendor (jaeger, zipkin,
    tempo, loki, prometheus, openobserve, signoz, uptrace, hyperdx, otel_clickhouse, elastic_apm, datadog, honeycomb,
    newrelic, axiom, grafana_cloud, dynatrace, betterstack) and to this environment's OTLP receiver: an OpenTelemetry
    Collector config and a Grafana Alloy config with both exporters in the same pipelines, the OTEL_EXPORTER_OTLP_* variables for SDK
    dual shipping, and vendor notes. Give an install (`integration`, its URLs fill the vendor side) or a `kind`.
    The key is a placeholder unless `mint_key` is true: then an ingest-only secret key (surfaces: sdk) is minted
    and returned once (needs keys:write; not available to models).
    """,
    permission: "integrations:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/obs/push_guide"},
    risk: :write,
    toolset: :integrations,
    secret_output: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", kind: "tempo", signals: ["traces"]},
        output: %{
          kind: "tempo",
          signals: ["traces"],
          endpoint: "https://ket.example.com/otlp",
          collector: "receivers:\n  otlp: ...\n",
          alloy: "otelcol.receiver.otlp \"default\" { ... }\n",
          env: %{"OTEL_EXPORTER_OTLP_ENDPOINT" => "https://ket.example.com/otlp"},
          vendor_exporter: "otlphttp/tempo",
          notes: [],
          key_id: nil,
          token: nil
        },
        note: "a Collector fan-out to Tempo and Ket"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]

    with {:ok, key, mod, inst} <- source(t, input),
         {:ok, token, key_id} <- key(actor, t, input, key) do
      signals = input.signals || Obs.signals(mod, "push")
      guide = Obs.guide(mod, key, inst, %{endpoint: endpoint(), key: token, signals: signals})
      {:ok, guide |> atomize() |> Map.merge(%{key_id: key_id, token: key_id && token})}
    end
  end

  defp source(t, %{integration: ref}) when is_binary(ref) do
    with {:ok, i} <- Integrations.get(t, ref),
         {:ok, mod} <- obs_kind(i.kind),
         {:ok, inst} <- Integrations.resolved(i, t.env_id),
         do: {:ok, i.kind, mod, inst}
  end

  defp source(_t, %{kind: kind}) when is_binary(kind) do
    with {:ok, mod} <- obs_kind(kind), do: {:ok, kind, mod, nil}
  end

  defp source(_t, _input), do: {:error, Error.new(:invalid_input, "give integration or kind")}

  defp obs_kind(kind) do
    with {:ok, mod} <- Kinds.fetch(kind) do
      if Obs.kind?(mod) and Obs.signals(mod, "push") != [],
        do: {:ok, mod},
        else: {:error, Error.new(:invalid_input, "#{kind} has no push guide")}
    end
  end

  defp key(_actor, _t, %{mint_key: m}, _kind) when m != true, do: {:ok, @placeholder, nil}

  defp key(actor, t, _input, kind) do
    cond do
      Actor.model?(actor) ->
        {:error,
         Error.new(:forbidden, "a minted key never reaches a model: call without mint_key")}

      not Authz.can?(actor, "keys:write", t) ->
        {:error, Error.new(:forbidden, "mint_key needs keys:write")}

      # a caller limited by its own key grants never mints an unrestricted key (keys.create's ceiling)
      is_map(actor.grants) ->
        {:error, Error.new(:forbidden, "a key with grants cannot mint an ingest key")}

      true ->
        mint(actor, t, kind)
    end
  end

  defp mint(actor, t, kind) do
    attrs = %{
      kind: :sk,
      org_id: t.org_id,
      env_id: t.env_id,
      name: "OTLP push (#{kind})",
      surfaces: ["sdk"],
      created_by: KeySchemas.creator_member(actor)
    }

    case Keys.issue(attrs) do
      {:ok, token, key} -> {:ok, token, key.id}
      {:error, _} -> {:error, Error.new(:internal, "the key could not be minted")}
    end
  end

  # the edge's OTLP base (`KET_PUBLIC_URL` + /otlp); a placeholder host without one
  defp endpoint do
    base = Keyword.get(Application.get_env(:ket, :boot, []), :public_url) || "https://<ket-host>"
    String.trim_trailing(base, "/") <> "/otlp"
  end

  defp atomize(guide), do: Map.new(guide, fn {k, v} -> {String.to_existing_atom(k), v} end)
end
