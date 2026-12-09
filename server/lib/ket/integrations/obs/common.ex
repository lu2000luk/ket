defmodule Ket.Integrations.Obs.Common do
  @moduledoc """
  What the first observability kinds share (#397): the install's HTTP client (`Ket.Connectors.Observability`: the
  egress guard, the tenant header, bearer or basic auth, a 4 MiB reply cap), its config schema (the 12 §7.2 data
  source settings, `export_endpoint`, and `Ket.Integrations.Obs.config_properties/1`), checks, pages and the
  normalized-query plumbing.
  """
  alias Ket.Connectors.Observability
  alias Ket.Error
  alias Ket.Integrations.Kinds.DataSources
  alias Ket.Integrations.Obs
  alias Ket.Integrations.Obs.Otlp
  alias Ket.Obs.Query

  @timeout 15_000

  @doc "The config schema of observability kind `mod`: the data source settings plus the pull and export ones."
  def config_schema(mod, example, extra \\ %{}) do
    base = DataSources.config_schema(example)

    props =
      base["properties"]
      |> Map.merge(Obs.config_properties(mod))
      |> Map.put("export_endpoint", %{
        "type" => "string",
        "format" => "uri",
        "maxLength" => 2048,
        "title" => "Export endpoint",
        "description" =>
          "Where Ket sends data, when it is not the base URL (e.g. the collector's :4318)"
      })
      |> Map.merge(extra)

    Map.put(base, "properties", props)
  end

  @doc "GET `path` with `query` on the install: `{:ok, json}`, `{:rate_limited, nil}` on 429, `{:error, message}`."
  def get(inst, path, query \\ %{}) do
    settings =
      inst.config
      |> Map.take(["base_url", "tenant", "headers"])
      |> Map.reject(fn {_, v} -> v in [nil, ""] end)

    creds = Map.take(inst.credentials || %{}, ["bearer_token", "username", "password"])

    with :ok <- Observability.validate(settings, creds) do
      case Observability.get(Observability.cfg(settings, creds), path, query, %{timeout: @timeout}) do
        {:ok, body} -> {:ok, body}
        {:error, %Error{details: %{status: 429}}} -> {:rate_limited, nil}
        {:error, %Error{details: %{status: 404}}} -> {:error, :not_found}
        {:error, %Error{message: m}} -> {:error, m}
        {:error, {:connect, m}} -> {:error, m}
        {:error, m} when is_binary(m) -> {:error, m}
      end
    end
  end

  @doc "A kind check: `get/3` of `path` as `:ok` or `{:error, message}`."
  def check(inst, path, query \\ %{}) do
    case get(inst, path, query) do
      {:ok, _} -> :ok
      {:rate_limited, _} -> :ok
      {:error, :not_found} -> {:error, "not found (HTTP 404): check the base URL"}
      {:error, m} -> {:error, m}
    end
  end

  @doc "A page of normalized items for `signal`: the OTLP/JSON request, the count, the newest time, full or not."
  def page(signal, items, limit, newest_ms) do
    {:ok,
     %{
       request: Otlp.request(signal, items),
       count: length(items),
       newest_ms: newest_ms,
       full: length(items) >= limit
     }}
  end

  @doc "The newest start (ms) of normalized spans, or nil."
  def newest_span(spans),
    do: spans |> Enum.map(&div(&1["start_ns"], 1_000_000)) |> Enum.max(fn -> nil end)

  @doc "Spans whose service passes the install's filter."
  def keep_services(inst, spans), do: Enum.filter(spans, &Obs.service?(inst, &1["service"]))

  @doc "A `{:error, message}` for a query shape the kind does not answer."
  def unsupported(kind, query),
    do: {:error, "#{kind} does not answer #{Query.shape(query)} queries"}

  @doc "The `trace_get` result of normalized spans (not_found when empty)."
  def trace_result([]), do: {:error, "trace not found"}
  def trace_result(spans), do: {:ok, %{"spans" => Enum.map(spans, &Otlp.view/1)}}

  @doc "Trace summaries from normalized spans grouped by trace, newest first, cut to `limit`."
  def summaries(spans, limit) do
    spans
    |> Enum.group_by(& &1["trace_id"])
    |> Enum.map(fn {tid, ss} ->
      start = ss |> Enum.map(& &1["start_ns"]) |> Enum.min()
      finish = ss |> Enum.map(& &1["end_ns"]) |> Enum.max()
      root = Enum.find(ss, &is_nil(&1["parent_span_id"])) || Enum.min_by(ss, & &1["start_ns"])

      %{
        "trace_id" => tid,
        "root_service" => root["service"],
        "root_name" => root["name"],
        "start_ms" => div(start, 1_000_000),
        "duration_ms" => (finish - start) / 1_000_000,
        "span_count" => length(ss),
        "error_count" => Enum.count(ss, &(&1["status_code"] == 2))
      }
    end)
    |> Enum.sort_by(& &1["start_ms"], :desc)
    |> Enum.take(limit)
  end

  @doc "Whether a trace summary passes a `trace_search`'s duration filters (applied after fetching)."
  def duration?(t, q) do
    (q.min_duration_ms == nil or t["duration_ms"] >= q.min_duration_ms) and
      (q.max_duration_ms == nil or t["duration_ms"] <= q.max_duration_ms)
  end

  @doc "An OTLP/JSON POST of `req` to `<endpoint>/v1/<signal>` (the install's `export_endpoint` or base URL)."
  def otlp_wire(inst, signal, req, prefix \\ "") do
    base =
      String.trim_trailing(inst.config["export_endpoint"] || inst.config["base_url"] || "", "/")

    {:ok,
     %{
       method: "POST",
       url: base <> prefix <> "/v1/" <> signal,
       headers: [{"content-type", "application/json"}],
       body: Jason.encode!(req)
     }}
  end

  @doc """
  `values` as one RE2 alternation (Tempo, Loki): only RE2 metacharacters are escaped, since RE2 refuses a backslash
  before a space or `#` (which `Regex.escape/1` adds).
  """
  def re2_alternation(values),
    do: Enum.map_join(values, "|", &String.replace(&1, ~r/[\\.+*?()|\[\]{}^$]/, "\\\\\\0"))

  @doc "A TraceQL / LogQL / PromQL double-quoted string literal."
  def quote_string(s), do: Jason.encode!(s)

  @doc "Microseconds and milliseconds as the vendor APIs take them."
  def us(ms), do: ms * 1000
end
