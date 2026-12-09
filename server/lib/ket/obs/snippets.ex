defmodule Ket.Obs.Snippets do
  @moduledoc """
  Setup snippets for the clients that read Ket through the query APIs (21 §5.3, `obs_api.connect_snippet`):
  `grafana` (data source provisioning YAML for Tempo and Jaeger), `jaeger_ui` (an nginx site serving the Jaeger UI
  build with its `/api/` proxied to Ket), `prometheus` (a scrape job for the product metrics, 21 §5.4) and `curl`.
  Every snippet uses the path form `/obs/v1/e/<env_id>/…`, so any key kind works, and the placeholder
  `$KET_OBS_KEY` for the key (Grafana expands it from its environment; the dashboard fills in a key it just
  created). The Prometheus query API (#405) adds its data source and `remote_read` to `prometheus`, Elasticsearch
  (#404) a client of its own.
  """

  @clients ~w(grafana jaeger_ui prometheus curl)

  @doc "The clients with snippets."
  def clients, do: @clients

  @doc "`[%{title, filename, language, content}]` for `client`, or nil for an unknown client."
  @spec for_client(String.t(), String.t(), String.t()) :: [map()] | nil
  def for_client(client, base_url, env_id) when client in @clients do
    base = "#{String.trim_trailing(base_url, "/")}/obs/v1/e/#{env_id}"
    build(client, base, env_id)
  end

  def for_client(_client, _base_url, _env_id), do: nil

  defp build("grafana", base, env_id) do
    [
      %{
        title: "Grafana data sources",
        filename: "provisioning/datasources/ket.yaml",
        language: "yaml",
        content: """
        apiVersion: 1
        datasources:
          - name: Ket Tempo
            uid: ket-tempo-#{env_id}
            type: tempo
            access: proxy
            url: #{base}/tempo
            jsonData:
              httpHeaderName1: Authorization
              search:
                filters: []
              nodeGraph:
                enabled: false
            secureJsonData:
              httpHeaderValue1: Bearer $KET_OBS_KEY
          - name: Ket Jaeger
            uid: ket-jaeger-#{env_id}
            type: jaeger
            access: proxy
            url: #{base}/jaeger
            jsonData:
              httpHeaderName1: Authorization
            secureJsonData:
              httpHeaderValue1: Bearer $KET_OBS_KEY
        """
      }
    ]
  end

  defp build("jaeger_ui", base, _env_id) do
    [
      %{
        title: "nginx site for Jaeger UI",
        filename: "jaeger-ui.conf",
        language: "nginx",
        content: """
        # serves the static Jaeger UI build (jaegertracing/jaeger-ui `packages/jaeger-ui/build`) and sends its API
        # calls to Ket; replace $KET_OBS_KEY with the key
        server {
          listen 16686;
          root /usr/share/jaeger-ui;

          location / {
            try_files $uri /index.html;
          }

          location /api/ {
            proxy_pass #{base}/jaeger/api/;
            proxy_set_header Authorization "Bearer $KET_OBS_KEY";
            proxy_ssl_server_name on;
          }
        }
        """
      }
    ]
  end

  defp build("prometheus", base, env_id) do
    uri = URI.parse(base)

    [
      %{
        title: "Prometheus scrape job",
        filename: "prometheus.yml",
        language: "yaml",
        content: """
        scrape_configs:
          - job_name: ket-product-#{env_id}
            scrape_interval: 60s
            scheme: #{uri.scheme}
            metrics_path: #{uri.path}/metrics
            authorization:
              credentials: $KET_OBS_KEY
            static_configs:
              - targets: ["#{authority(uri)}"]
        """
      }
    ]
  end

  defp build("curl", base, _env_id) do
    [
      %{
        title: "TraceQL search",
        filename: "search.sh",
        language: "shell",
        content: """
        curl -G -H "Authorization: Bearer $KET_OBS_KEY" "#{base}/tempo/api/search" \\
          --data-urlencode 'q={ status = error } | count() > 1' \\
          --data-urlencode "start=$(($(date +%s) - 3600))" --data-urlencode "end=$(date +%s)"
        """
      },
      %{
        title: "Product metrics scrape",
        filename: "metrics.sh",
        language: "shell",
        content: """
        curl -H "Authorization: Bearer $KET_OBS_KEY" -H "Accept: application/openmetrics-text" "#{base}/metrics"
        """
      },
      %{
        title: "Jaeger services",
        filename: "services.sh",
        language: "shell",
        content: """
        curl -H "Authorization: Bearer $KET_OBS_KEY" "#{base}/jaeger/api/services"
        """
      }
    ]
  end

  defp authority(%URI{host: host, port: port, scheme: scheme}) do
    if port && port != URI.default_port(scheme), do: "#{host}:#{port}", else: host
  end
end
