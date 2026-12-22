defmodule Ket.Integrations.Kinds.DataSources do
  @moduledoc """
  Kinds `prometheus`, `loki` and `tempo` (12 §7.2, #241): observability backends as `data_source` installs. They
  share the connector drivers of the same name (`Ket.Connectors.Prometheus`, `.Loki`, `.Tempo`), so an install's
  `integrations.query` (`{op, ...arguments}`) runs exactly what `connectors.query` and a script's
  `utils.app.db(name)` run, with the same limits (500 series and 200 000 points, 5000 log lines, 100 traces, 4 MiB
  replies). `test/2` and `health/2` run the driver's ping (an instant `vector(1)` query, the label list, the tag
  list).

  Config: `base_url`, `tenant` (`X-Scope-OrgID`), `headers` (non-secret); credentials (write-only): `bearer_token`,
  or `username` + `password` (Grafana Cloud: instance id and access-policy token).

  Extended (21 §3.3, #397): each is also an observability kind (`Ket.Integrations.Obs`) with pull, backfill,
  federated queries and export; the vendor code is `Ket.Integrations.Obs.Prometheus`, `.Loki` and `.Tempo`.
  """

  alias Ket.Connectors.{Driver, Observability}

  @timeout 10_000
  @max_rows 1000

  @doc "The config JSON Schema shared by the three kinds."
  def config_schema(example) do
    %{
      "type" => "object",
      "properties" => %{
        "base_url" => %{
          "type" => "string",
          "format" => "uri",
          "maxLength" => 2048,
          "title" => "Base URL",
          "examples" => [example]
        },
        "tenant" => %{
          "type" => "string",
          "maxLength" => 200,
          "pattern" => "^[A-Za-z0-9_.|-]+$",
          "title" => "Tenant",
          "description" => "Sent as X-Scope-OrgID (Mimir, Loki, Tempo multi-tenancy)"
        },
        "bearer_token" => %{
          "type" => "string",
          "maxLength" => 4096,
          "title" => "Bearer token",
          "writeOnly" => true
        },
        "username" => %{
          "type" => "string",
          "maxLength" => 256,
          "title" => "Username",
          "description" => "Grafana Cloud: the instance id",
          "writeOnly" => true
        },
        "password" => %{
          "type" => "string",
          "maxLength" => 4096,
          "title" => "Password or token",
          "writeOnly" => true
        }
      },
      "required" => ["base_url"]
    }
  end

  @doc "The driver's ping as an integration check."
  def check(driver, install) do
    with {:ok, cfg} <- cfg(driver, install) do
      case driver.ping(cfg, @timeout) do
        :ok -> :ok
        {:error, m} -> {:error, m}
      end
    end
  end

  @doc "Runs `query` (`%{\"op\" => kind_op, ...arguments}`) through the driver."
  def query(driver, install, query) do
    op = query["op"] || query[:op]
    args = query |> Map.new(fn {k, v} -> {to_string(k), v} end) |> Map.delete("op")

    opts = %{
      access: :read,
      timeout: @timeout,
      max_rows: @max_rows,
      statement_timeout_ms: @timeout
    }

    with {:ok, cfg} <- cfg(driver, install),
         true <- is_binary(op) || {:error, "query.op is required (the kind op, e.g. query_range)"} do
      case driver.query(cfg, op, args, opts) do
        {:ok, result} -> {:ok, Driver.json(result)}
        {:error, {:connect, m}} -> {:error, m}
        {:error, %Ket.Error{message: m}} -> {:error, m}
      end
    end
  end

  defp cfg(driver, install) do
    settings =
      install.config
      |> Map.take(["base_url", "tenant", "headers"])
      |> Map.reject(fn {_, v} -> v in [nil, ""] end)

    creds = Map.take(install.credentials, ["bearer_token", "username", "password"])

    case driver.validate(settings, creds) do
      :ok -> {:ok, Observability.cfg(settings, creds)}
      {:error, m} -> {:error, m}
    end
  end

  defmodule Prometheus do
    @moduledoc "Kind `prometheus` (12 §7.2): Prometheus, Mimir, Thanos, VictoriaMetrics, Grafana Cloud Metrics."
    @behaviour Ket.Integrations.Kind
    @behaviour Ket.Integrations.Obs
    alias Ket.Integrations.AlertSource
    alias Ket.Integrations.Kinds.{AlertmanagerReceiver, DataSources}
    alias Ket.Integrations.Obs
    alias Ket.Integrations.Obs.Common
    alias Ket.Integrations.Obs.Prometheus, as: Vendor

    @impl Ket.Integrations.Kind
    def meta,
      do: %{
        title: "Prometheus",
        category: :observability,
        description:
          "PromQL queries in dashboards, alert rules and scripts; its Alertmanager's alerts in as incidents.",
        inbound: [scheme: :bearer],
        docs: "docs/admin/integrations/prometheus-loki-tempo.md"
      }

    @impl Ket.Integrations.Kind
    def config_schema,
      do:
        Common.config_schema(
          __MODULE__,
          "https://prometheus-prod-01-eu-west-0.grafana.net/api/prom",
          Map.put(Vendor.config_properties(), "forward", AlertSource.forward_property())
        )

    @impl Ket.Integrations.Kind
    def capabilities, do: ["data_source", "alert_source" | Obs.capabilities(Vendor.matrix())]

    # its Alertmanager's webhook receiver (12 §7.2, §10.3)
    @impl Ket.Integrations.Kind
    defdelegate receive(install, request, opts), to: AlertmanagerReceiver

    @impl Ket.Integrations.Kind
    def test(install, _opts) do
      with :ok <- DataSources.check(Ket.Connectors.Prometheus, install),
           do: {:ok, %{"query" => "vector(1)"}}
    end

    @impl Ket.Integrations.Kind
    def health(install, _opts), do: DataSources.check(Ket.Connectors.Prometheus, install)

    @impl Ket.Integrations.Kind
    def query(install, %{__struct__: _} = q, opts), do: Vendor.query(install, q, opts)

    def query(install, query, _opts),
      do: DataSources.query(Ket.Connectors.Prometheus, install, query)

    @impl Ket.Integrations.Kind
    def sync(inst, args, opts), do: Obs.sync(__MODULE__, inst, args, opts)

    @impl Ket.Integrations.Obs
    defdelegate matrix(), to: Vendor

    @impl Ket.Integrations.Obs
    defdelegate push_guide(inst, opts), to: Vendor

    @impl Ket.Integrations.Obs
    def pull(inst, req, _opts), do: Vendor.page(inst, req)

    @impl Ket.Integrations.Obs
    def backfill(inst, req, _opts), do: Vendor.page(inst, req)

    @impl Ket.Integrations.Obs
    defdelegate encode(inst, signal, req), to: Vendor
  end

  defmodule Loki do
    @moduledoc "Kind `loki` (12 §7.2): Grafana Loki and Grafana Cloud Logs."
    @behaviour Ket.Integrations.Kind
    @behaviour Ket.Integrations.Obs
    alias Ket.Integrations.Kinds.DataSources
    alias Ket.Integrations.Obs
    alias Ket.Integrations.Obs.Common
    alias Ket.Integrations.Obs.Loki, as: Vendor

    @impl Ket.Integrations.Kind
    def meta,
      do: %{
        title: "Loki",
        category: :observability,
        description: "LogQL log and metric queries in dashboards and scripts.",
        docs: "docs/admin/integrations/prometheus-loki-tempo.md"
      }

    @impl Ket.Integrations.Kind
    def config_schema,
      do:
        Common.config_schema(
          __MODULE__,
          "https://logs-prod-eu-west-0.grafana.net",
          Vendor.config_properties()
        )

    @impl Ket.Integrations.Kind
    def capabilities, do: ["data_source" | Obs.capabilities(Vendor.matrix())]

    @impl Ket.Integrations.Kind
    def test(install, _opts) do
      with :ok <- DataSources.check(Ket.Connectors.Loki, install),
           do: {:ok, %{"labels" => "ok"}}
    end

    @impl Ket.Integrations.Kind
    def health(install, _opts), do: DataSources.check(Ket.Connectors.Loki, install)

    @impl Ket.Integrations.Kind
    def query(install, %{__struct__: _} = q, opts), do: Vendor.query(install, q, opts)

    def query(install, query, _opts), do: DataSources.query(Ket.Connectors.Loki, install, query)

    @impl Ket.Integrations.Kind
    def sync(inst, args, opts), do: Obs.sync(__MODULE__, inst, args, opts)

    @impl Ket.Integrations.Obs
    defdelegate matrix(), to: Vendor

    @impl Ket.Integrations.Obs
    defdelegate push_guide(inst, opts), to: Vendor

    @impl Ket.Integrations.Obs
    def pull(inst, req, _opts), do: Vendor.page(inst, req)

    @impl Ket.Integrations.Obs
    def backfill(inst, req, _opts), do: Vendor.page(inst, req)

    @impl Ket.Integrations.Obs
    defdelegate encode(inst, signal, req), to: Vendor
  end

  defmodule Tempo do
    @moduledoc "Kind `tempo` (12 §7.2): Grafana Tempo and Grafana Cloud Traces."
    @behaviour Ket.Integrations.Kind
    @behaviour Ket.Integrations.Obs
    alias Ket.Integrations.Kinds.DataSources
    alias Ket.Integrations.Obs
    alias Ket.Integrations.Obs.Common
    alias Ket.Integrations.Obs.Tempo, as: Vendor

    @impl Ket.Integrations.Kind
    def meta,
      do: %{
        title: "Tempo",
        category: :observability,
        description: "Traces by id and TraceQL search in dashboards and scripts.",
        docs: "docs/admin/integrations/prometheus-loki-tempo.md"
      }

    @impl Ket.Integrations.Kind
    def config_schema,
      do: Common.config_schema(__MODULE__, "https://tempo-prod-eu-west-0.grafana.net/tempo")

    @impl Ket.Integrations.Kind
    def capabilities, do: ["data_source" | Obs.capabilities(Vendor.matrix())]

    @impl Ket.Integrations.Kind
    def test(install, _opts) do
      with :ok <- DataSources.check(Ket.Connectors.Tempo, install),
           do: {:ok, %{"tags" => "ok"}}
    end

    @impl Ket.Integrations.Kind
    def health(install, _opts), do: DataSources.check(Ket.Connectors.Tempo, install)

    @impl Ket.Integrations.Kind
    def query(install, %{__struct__: _} = q, opts), do: Vendor.query(install, q, opts)

    def query(install, query, _opts), do: DataSources.query(Ket.Connectors.Tempo, install, query)

    @impl Ket.Integrations.Kind
    def sync(inst, args, opts), do: Obs.sync(__MODULE__, inst, args, opts)

    @impl Ket.Integrations.Obs
    defdelegate matrix(), to: Vendor

    @impl Ket.Integrations.Obs
    defdelegate push_guide(inst, opts), to: Vendor

    @impl Ket.Integrations.Obs
    def pull(inst, req, _opts), do: Vendor.page(inst, req)

    @impl Ket.Integrations.Obs
    def backfill(inst, req, _opts), do: Vendor.page(inst, req)

    @impl Ket.Integrations.Obs
    defdelegate encode(inst, signal, req), to: Vendor
  end
end
