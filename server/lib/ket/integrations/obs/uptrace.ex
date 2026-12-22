defmodule Ket.Integrations.Obs.Uptrace do
  @moduledoc """
  Kind `uptrace` (21 §3.3–§3.4, #398; Uptrace Cloud and self-hosted): spans and logs through the public JSON API
  (`GET /api/v1/tracing/{project_id}/spans` with `time_gte`, `time_lt`, `trace_id`, `limit`; logs are its `log`
  spans), trace search and tags through the Tempo-compatible API (`/api/tempo/{project_id}`), metrics through the
  Prometheus-compatible one (`/api/prometheus/{project_id}`). Auth: a user's API token as a bearer token. Export is
  OTLP/HTTP with the project's DSN in `uptrace-dsn`.

  The spans API has no order, cursor or filter besides the trace id: a page is what one request returns, `full` when
  the reply says `hasMore` (the runner then halves the window), and a log search filters after fetching. Uptrace
  stores attribute names with underscores (`http_route`), so pulled items carry those.
  """
  @behaviour Ket.Integrations.Kind
  @behaviour Ket.Integrations.Obs

  alias Ket.Integrations.Obs
  alias Ket.Integrations.Obs.{Common, Otlp, Prometheus, Tempo}
  alias Ket.Obs.Query

  @all ~w(traces logs metrics)
  @range %{"page_size" => 10_000, "max_range_s" => 86_400}
  @log_attrs ~w(service_name log_severity log_severity_number log_message)

  @matrix %{
    "push" => Obs.row(@all),
    "pull" => Obs.row(@all, @range),
    "federated" => Obs.row(@all, %{"page_size" => 10_000}),
    "backfill" => Obs.row(@all, @range),
    "export" => Obs.row(@all, %{"format" => "otlp"}),
    "verify" => []
  }

  @impl Ket.Integrations.Kind
  def meta,
    do: %{
      title: "Uptrace",
      category: :observability,
      description:
        "Traces, logs and metrics pulled, backfilled and searched live from Uptrace; Ket's data sent by OTLP.",
      docs: "docs/admin/integrations/open-source-observability.md"
    }

  @impl Ket.Integrations.Kind
  def config_schema do
    schema =
      Common.config_schema(
        __MODULE__,
        "https://api.uptrace.dev",
        Prometheus.config_properties()
        |> Map.delete("export_api")
        |> Map.merge(Common.lookback_property())
        |> Map.merge(%{
          "tenant" => nil,
          "username" => nil,
          "password" => nil,
          "project_id" =>
            Common.text_setting("Project ID", "The number in the project's URL",
              pattern: "^[0-9]{1,20}$",
              maxLength: 20
            ),
          "bearer_token" =>
            Common.text_setting(
              "API token",
              "A user token (Uptrace profile page); not usable with SSO",
              secret: true,
              maxLength: 4096
            ),
          "dsn" => Common.text_setting("Project DSN", "For sending data", secret: true)
        })
      )

    Map.put(schema, "required", ["base_url", "project_id"])
  end

  @impl Ket.Integrations.Kind
  def capabilities, do: Obs.capabilities(@matrix)

  @impl Ket.Integrations.Kind
  def test(inst, _opts) do
    case ping(inst) do
      {:ok, _spans, _more?} -> {:ok, %{"spans" => "ok"}}
      {:rate_limited, _} -> {:ok, %{"rate_limited" => true}}
      failure -> Common.failed(failure)
    end
  end

  @impl Ket.Integrations.Kind
  def health(inst, _opts) do
    case ping(inst) do
      {:ok, _spans, _more?} -> :ok
      {:rate_limited, _} -> :ok
      failure -> Common.failed(failure)
    end
  end

  defp ping(inst) do
    now = System.system_time(:millisecond)
    spans(inst, %{}, {now - 60_000, now}, 1)
  end

  @impl Ket.Integrations.Kind
  def sync(inst, args, opts), do: Obs.sync(__MODULE__, inst, args, opts)

  @impl Ket.Integrations.Obs
  def matrix, do: @matrix

  @impl Ket.Integrations.Obs
  def push_guide(inst, _opts) do
    Common.otlp_guide(
      "uptrace",
      Common.export_base(inst) || "https://api.uptrace.dev",
      [{"uptrace-dsn", "<UPTRACE_DSN>"}],
      [
        "The DSN is on the project's settings page; self-hosted Uptrace takes OTLP/HTTP on the same port as its API.",
        "Uptrace prefers delta metrics: add the cumulativetodelta processor to its metrics pipeline."
      ]
    )
  end

  @impl Ket.Integrations.Obs
  def pull(inst, req, _opts), do: page(inst, req)

  @impl Ket.Integrations.Obs
  def backfill(inst, req, _opts), do: page(inst, req)

  @impl Ket.Integrations.Obs
  def encode(inst, signal, req) do
    case (inst.credentials || %{})["dsn"] do
      dsn when is_binary(dsn) ->
        # the user token is for the query API; ingest takes the DSN alone
        Common.otlp_wire(inst, signal, req, "", headers: [{"uptrace-dsn", dsn}], auth: false)

      _ ->
        {:error, "dsn is not set: copy the project's DSN from Uptrace to send data"}
    end
  end

  # --- reads --------------------------------------------------------------------------------------------------------

  defp page(inst, %{signal: "metrics"} = req),
    do: Prometheus.page(compatible(inst, "prometheus"), req)

  defp page(inst, %{signal: signal, from_ms: from, to_ms: to, limit: limit}) do
    with {:ok, rows, more?} <- spans(inst, %{}, {from, to}, limit),
         do: Common.page(inst, signal, items(signal, rows), more?)
  end

  # one request: the API has no cursor. A reply over 4 MiB is asked again for fewer rows, which then says `hasMore`
  defp spans(inst, params, {from, to}, limit) do
    query =
      Map.merge(params, %{
        "time_gte" => Common.iso(from),
        "time_lt" => Common.iso(to),
        "limit" => limit
      })

    case Common.request(inst, "GET", "api/v1/tracing/#{project(inst)}/spans", query: query) do
      {:ok, %{"spans" => spans} = body} -> {:ok, List.wrap(spans), body["hasMore"] == true}
      {:ok, _} -> {:error, "the reply is not an Uptrace API result"}
      {:error, :too_large} when limit > 1 -> spans(inst, params, {from, to}, div(limit, 2))
      failure -> Common.failed(failure)
    end
  end

  defp project(inst), do: inst.config["project_id"]

  defp compatible(inst, api),
    do: put_in(inst.config["base_url"], Obs.url(inst, "/api/#{api}/#{project(inst)}"))

  # --- rows ---------------------------------------------------------------------------------------------------------

  # logs and span events are rows of the same table, told apart by eventName
  defp items("traces", rows) do
    rows
    |> Enum.filter(&(&1["eventName"] in [nil, ""] and &1["type"] != "log"))
    |> Enum.map(&span/1)
    |> Enum.filter(&(&1["trace_id"] && &1["span_id"]))
  end

  defp items("logs", rows) do
    rows
    |> Enum.filter(&(&1["type"] == "log" or &1["eventName"] == "log"))
    |> Enum.map(&log/1)
  end

  defp span(r) do
    attrs = r["attrs"] || %{}
    start = Common.iso_ns(r["time"]) || 0

    %{
      "trace_id" => id(r["traceId"]),
      "span_id" => id(r["id"]),
      "parent_span_id" => id(r["parentId"]),
      "name" => first([r["name"], r["displayName"]]),
      "kind" => Otlp.kind_number(r["kind"]),
      "status_code" => Map.get(%{"error" => 2, "ok" => 1}, r["statusCode"], 0),
      "status_message" => r["statusMessage"],
      "service" => first([attrs["service_name"], "unknown_service"]),
      "start_ns" => start,
      # duration is in microseconds
      "end_ns" => start + (Otlp.int(r["duration"]) || 0) * 1000,
      "attributes" => Map.delete(attrs, "service_name"),
      "resource" => %{},
      "events" => for(e <- List.wrap(r["events"]), do: event(e, start)),
      "links" => Enum.flat_map(List.wrap(r["links"]), &link/1)
    }
  end

  defp event(e, start),
    do: %{
      "time_ns" => Common.iso_ns(e["time"]) || start,
      "name" => e["name"] || "",
      "attributes" => e["attrs"] || %{}
    }

  defp link(l) do
    case {id(l["traceId"]), id(l["spanId"])} do
      {t, s} when is_binary(t) and is_binary(s) ->
        [%{"trace_id" => t, "span_id" => s, "attributes" => l["attrs"] || %{}}]

      _ ->
        []
    end
  end

  defp log(r) do
    attrs = r["attrs"] || %{}
    text = first([attrs["log_severity"], ""])

    %{
      "time_ns" => Common.iso_ns(r["time"]) || 0,
      "service" => first([attrs["service_name"], "unknown_service"]),
      "severity_number" => Otlp.int(attrs["log_severity_number"]) || Common.severity_number(text),
      "severity_text" => String.downcase(text),
      "body" => to_string(first([attrs["log_message"], r["displayName"], ""])),
      "trace_id" => id(r["traceId"]),
      # a log row's own id is Uptrace's; its parent is the span it was logged in
      "span_id" => id(r["parentId"]),
      "attributes" => Map.drop(attrs, @log_attrs),
      "resource" => %{}
    }
  end

  defp first(values), do: Enum.find(values, List.last(values), &(&1 not in [nil, ""]))

  # hex ids (a trace id may be written as a UUID); all zeros is "none"
  defp id(s) when is_binary(s) do
    hex = Otlp.hex(String.replace(s, "-", ""))
    if hex && hex =~ ~r/[^0]/, do: hex
  end

  defp id(_), do: nil

  # --- normalized queries -------------------------------------------------------------------------------------------

  @impl Ket.Integrations.Kind
  def query(inst, %Query.TraceGet{trace_id: id} = q, _opts) do
    case spans(inst, %{"trace_id" => id}, Common.trace_window(inst, q), 10_000) do
      {:ok, rows, _more?} -> "traces" |> items(rows) |> Common.trace_result()
      failure -> Common.query_failed(failure)
    end
  end

  def query(inst, %Query.TraceSearch{} = q, opts),
    do: Tempo.query(compatible(inst, "tempo"), q, opts)

  def query(inst, %Query.LogSearch{} = q, _opts) do
    params = if q.trace_id, do: %{"trace_id" => q.trace_id}, else: %{}

    case spans(inst, params, {q.from_ms, q.to_ms}, 10_000) do
      {:ok, rows, more?} ->
        logs = "logs" |> items(rows) |> Enum.filter(&attributes?(&1, q.attributes))
        {:ok, result} = Common.log_result({:ok, logs, more?}, q)
        # unordered rows: with more behind them, the newest may be missing whatever was found
        {:ok, %{result | "partial" => more?}}

      failure ->
        Common.query_failed(failure)
    end
  end

  def query(inst, %Query.MetricRange{} = q, opts),
    do:
      Prometheus.query(
        compatible(inst, "prometheus"),
        %{q | name: Common.underscored(q.name)},
        opts
      )

  def query(inst, %Query.Labels{signal: "metrics"} = q, opts),
    do: Prometheus.query(compatible(inst, "prometheus"), q, opts)

  def query(inst, %Query.Labels{signal: "traces"} = q, opts),
    do: Tempo.query(compatible(inst, "tempo"), q, opts)

  # the API lists no log attributes: they come from the newest rows of the window
  def query(inst, %Query.Labels{signal: "logs", name: name} = q, _opts) do
    case spans(inst, %{}, {q.from_ms, q.to_ms}, 1000) do
      {:ok, rows, _more?} -> {:ok, "logs" |> items(rows) |> log_labels(name)}
      failure -> Common.query_failed(failure)
    end
  end

  def query(_inst, _q, _opts), do: {:error, "uptrace answers normalized queries (Ket.Obs.Query)"}

  defp log_labels(logs, nil) do
    names = logs |> Enum.flat_map(&Map.keys(&1["attributes"])) |> Enum.uniq() |> Enum.sort()
    %{"names" => ["service_name" | names]}
  end

  defp log_labels(logs, name) do
    values =
      if name in ["service_name", "service.name"],
        do: Enum.map(logs, & &1["service"]),
        else: Enum.map(logs, & &1["attributes"][Common.underscored(name)])

    %{"values" => values |> Enum.reject(&is_nil/1) |> Enum.map(&Common.text/1) |> Enum.uniq()}
  end

  defp attributes?(log, pairs) do
    Enum.all?(pairs, fn {k, v} ->
      value = log["attributes"][Common.underscored(k)]
      value != nil and Common.text(value) == v
    end)
  end
end
