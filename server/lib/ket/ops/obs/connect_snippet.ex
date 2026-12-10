defmodule Ket.Ops.Obs.ConnectSnippet do
  @moduledoc "Op `obs_api.connect_snippet` (21 §5.3, §12): setup snippets for the clients of the query APIs."

  alias Ket.Error
  alias Ket.Obs.Snippets
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ObsConnectSnippetInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        client: %Schema{type: :string, enum: ["grafana", "prometheus", "jaeger_ui", "curl"]},
        base_url: %Schema{
          type: :string,
          maxLength: 512,
          description: "Ket's public URL as the client reaches it (default KET_PUBLIC_URL)"
        }
      },
      required: [:env_id, :client],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ObsConnectSnippetOutput",
      type: :object,
      properties: %{
        client: %Schema{type: :string},
        snippets: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              title: %Schema{type: :string},
              filename: %Schema{type: :string},
              language: %Schema{type: :string},
              content: %Schema{type: :string, description: "uses the placeholder $KET_OBS_KEY"}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "obs_api.connect_snippet",
    summary: "Get setup snippets for Grafana, Jaeger UI, Prometheus or curl",
    description: """
    Returns copy-paste setup for a client of this environment's read-only query APIs: grafana (data source
    provisioning YAML for Tempo, Jaeger, Loki, Elasticsearch and Prometheus), prometheus (remote_read config for a
    Prometheus server and a scrape config for the product metrics at /obs/v1/metrics), jaeger_ui (an nginx site
    serving the Jaeger UI with its API proxied to Ket) or curl (a TraceQL search, a Jaeger call, a metrics scrape, a
    LogQL query, an Elasticsearch search and a PromQL query). Snippets use the path form /obs/v1/e/<env_id>/… and the
    placeholder $KET_OBS_KEY for a key with analytics:read and the obs surface (a service account key or this
    environment's secret key). base_url defaults to KET_PUBLIC_URL.
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/obs/connect_snippet"},
    risk: :read,
    toolset: :events,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          client: "curl",
          base_url: "https://ket.example.com"
        },
        output: %{
          client: "curl",
          snippets:
            Snippets.for_client(
              "curl",
              "https://ket.example.com",
              "env_01h455vb4pex5vsknk084sn02q"
            )
        },
        note: "curl calls"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    base = input.base_url || public_url()

    if base =~ ~r{\Ahttps?://[^\s"'`$]+\z} do
      {:ok,
       %{
         client: input.client,
         snippets: Snippets.for_client(input.client, base, opts[:target].env_id)
       }}
    else
      {:error, Error.new(:invalid_input, "base_url must be an http(s) URL")}
    end
  end

  defp public_url,
    do: Keyword.get(Application.get_env(:ket, :boot, []), :public_url) || "http://localhost:8080"
end
