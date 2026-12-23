defmodule Ket.Cloudflare.WorkersLogs do
  @moduledoc """
  Workers Logs read at Cloudflare (28 §19 idea 6, #587), the observability side of kind `cloudflare`
  (`Ket.Integrations.Obs`): `query/2` answers a federated `log_search` or `labels` query, `page/2` one page of the
  backfill ("import the last 7 days": `integrations.backfill`). Both ask
  `POST /accounts/{id}/workers/observability/telemetry/query` for every account of the connection.

  - Cloudflare has only what a worker persists there (`observability.logs.persist`), for at most 7 days: a worker
    whose logs only go to Ket has nothing to find, and Ket has them already.
  - It filters the time, services, the trace and known attributes; text, pattern and severity are checked again here
    (`Obs.Common.log_result/2`), because its text search looks into every field.
  - Imported rows are `source = import:cloudflare` and carry the attributes of the OTLP export (`cloudflare.*`). A row
    that already came over another path is stored again when its text or time differs there: import a time from
    before the export was on.

  https://developers.cloudflare.com/api/resources/workers/subresources/observability/subresources/telemetry/methods/query/
  """
  alias Ket.Cloudflare.Api
  alias Ket.Error
  alias Ket.Integrations.Obs
  alias Ket.Integrations.Obs.Common
  alias Ket.Obs.Query

  # Cloudflare's own limits
  @page 2_000
  @retention_days 7

  # the attributes Ket gives a row and where Cloudflare keeps them
  @keys %{
    "cloudflare.script_name" => "$workers.scriptName",
    "cloudflare.script_version.id" => "$workers.scriptVersion.id",
    "cloudflare.outcome" => "$workers.outcome",
    "cloudflare.entrypoint" => "$workers.entrypoint",
    "cloudflare.ray_id" => "$metadata.rayId",
    "faas.invocation_id" => "$workers.requestId",
    "faas.trigger" => "$workers.eventType"
  }

  @doc "What the kind can do with logs."
  @spec matrix() :: map()
  def matrix,
    do: %{
      "push" => Obs.row([]),
      "pull" => Obs.row([]),
      "federated" =>
        Obs.row(["logs"], %{"page_size" => @page, "retention_days" => @retention_days}),
      "backfill" =>
        Obs.row(["logs"], %{
          "page_size" => @page,
          "max_range_s" => 86_400,
          "retention_days" => @retention_days
        }),
      "export" => Obs.row([]),
      "verify" => []
    }

  # --- queries ------------------------------------------------------------------------------------------------------

  @doc "The answer of a normalized query (`Ket.Obs.Query`)."
  @spec query(map(), struct()) :: {:ok, map()} | {:error, String.t()}
  def query(inst, %Query.LogSearch{} = q) do
    found =
      each(inst, fn api, account ->
        Common.collect(q.limit, @page, nil, &events(api, account, search(q), &1, &2))
      end)

    # shortcut: Cloudflare answers newest first, so the oldest rows of a longer list are not found; narrow the range
    with {:ok, _, true} <- found,
         %{direction: "forward"} <- q,
         {:ok, result} <- Common.log_result(found, q) do
      {:ok, %{result | "partial" => true}}
    else
      _ -> Common.log_result(found, q)
    end
  end

  def query(inst, %Query.Labels{signal: "logs", name: nil} = q) do
    names = Map.new(@keys, fn {k, v} -> {v, k} end)

    with {:ok, rows, _} <- each(inst, &labels(&1, &2, "keys", range(q))) do
      {:ok, %{"names" => rows |> Enum.map(&(names[&1["key"]] || &1["key"])) |> uniq()}}
    end
    |> labelled()
  end

  def query(inst, %Query.Labels{signal: "logs", name: name} = q) do
    ask = Map.merge(range(q), %{key: key(name), type: "string", datasets: []})

    with {:ok, rows, _} <- each(inst, &labels(&1, &2, "values", ask)) do
      {:ok, %{"values" => rows |> Enum.map(&to_string(&1["value"])) |> uniq()}}
    end
    |> labelled()
  end

  def query(_inst, q), do: Common.unsupported("cloudflare", q)

  defp labelled({:ok, _} = ok), do: ok
  defp labelled(failure), do: Common.query_failed(failure)

  defp labels(api, account, what, body) do
    with {:ok, rows} <- ask(api, account, what, body), do: {:ok, List.wrap(rows), false}
  end

  defp uniq(list), do: list |> Enum.reject(&(&1 in [nil, ""])) |> Enum.uniq() |> Enum.sort()

  defp key(name), do: @keys[name] || name

  defp range(q), do: %{from: q.from_ms, to: q.to_ms}

  defp search(q) do
    %{
      from: q.from_ms,
      to: q.to_ms,
      needle: needle(q),
      filters:
        [
          q.services != [] && filter("$metadata.service", "in", Enum.join(q.services, ",")),
          q.trace_id && filter("$metadata.traceId", "eq", q.trace_id)
          | Enum.map(q.attributes, &attribute/1)
        ]
        |> Enum.filter(& &1)
    }
  end

  defp needle(%{contains: s}) when is_binary(s), do: %{value: s, matchCase: true}

  defp needle(%{regex: s}) when is_binary(s),
    do: %{value: s, isRegex: true, matchCase: true}

  defp needle(_q), do: nil

  # a ray id is asked for with or without its data center
  defp attribute({"cloudflare.ray_id", v}),
    do: filter(key("cloudflare.ray_id"), "starts_with", v |> String.split("-") |> hd())

  defp attribute({k, v}), do: filter(key(k), "eq", v)

  defp filter(key, op, value), do: %{key: key, operation: op, type: "string", value: value}

  # --- backfill -----------------------------------------------------------------------------------------------------

  @doc "One page of a backfill (`Ket.Integrations.Obs`)."
  @spec page(map(), Obs.page_request()) :: Obs.page_result()
  def page(inst, %{from_ms: from, to_ms: to, limit: limit}) do
    # the window is half open, Cloudflare's timeframe is not
    ask = %{from: from, to: to - 1, needle: nil, filters: []}

    found =
      each(inst, fn api, account ->
        with {:ok, items, _next} <- events(api, account, ask, nil, limit),
             do: {:ok, items, length(items) >= limit}
      end)

    with {:ok, items, full?} <- found, do: Common.page(inst, "logs", items, full?)
  end

  # --- Cloudflare ---------------------------------------------------------------------------------------------------

  # what `fun` finds in every account, or the first failure
  defp each(inst, fun) do
    api = Api.resolved(inst)

    Enum.reduce_while(api.accounts, {:ok, [], false}, fn account, {:ok, acc, more?} ->
      case fun.(api, account) do
        {:ok, items, more_here?} -> {:cont, {:ok, acc ++ items, more? or more_here?}}
        failure -> {:halt, failure}
      end
    end)
  end

  # `{:ok, items, next}`: Cloudflare's cursor is the id of the last event
  defp events(api, account, q, cursor, limit) do
    params = %{datasets: [], filters: q.filters, filterCombination: "and"}
    params = if q.needle, do: Map.put(params, :needle, q.needle), else: params

    body = %{
      # any name does for a query that brings its parameters; `dry` keeps it out of the account's history
      queryId: "ket",
      dry: true,
      view: "events",
      limit: limit,
      timeframe: %{from: q.from, to: q.to},
      parameters: params
    }

    body = if cursor, do: Map.merge(body, %{offset: cursor, offsetDirection: "next"}), else: body

    with {:ok, result} <- ask(api, account, "query", body) do
      rows = List.wrap(get_in(result, ["events", "events"]))
      last = List.last(rows)["$metadata"]["id"]
      {:ok, Enum.map(rows, &item/1), if(length(rows) >= limit, do: last)}
    end
  end

  defp ask(api, account, what, body) do
    path = ["accounts", account, "workers", "observability", "telemetry", what]

    case Api.request(api, "POST", path, :destinations_read, json: body) do
      {:ok, result, _} -> {:ok, result}
      {:error, %Error{code: :rate_limited} = e} -> {:rate_limited, retry_ms(e)}
      {:error, %Error{message: m}} -> {:error, m}
    end
  end

  defp retry_ms(%{details: %{retry_after: s}}) when is_integer(s), do: s * 1_000
  defp retry_ms(_), do: nil

  @doc false
  # an event of Workers Logs as a normalized log record (`Ket.Integrations.Obs.Otlp`)
  def item(e) do
    m = map(e["$metadata"])
    w = map(e["$workers"])
    level = m["level"] || if(m["error"], do: "error", else: "info")

    %{
      "time_ns" => time_ns(m["timestampNs"], e["timestamp"]),
      "service" => m["service"] || w["scriptName"] || "unknown_service",
      "severity_text" => level,
      "severity_number" => if(level == "log", do: 9, else: Common.severity_number(level)),
      "body" => body(m, e["source"], w),
      "trace_id" => hex(m["traceId"] || w["traceId"], 32),
      "span_id" => hex(m["spanId"] || w["spanId"], 16),
      "attributes" => Map.merge(fields(e["source"]), attributes(m, w)),
      "resource" => %{"cloud.provider" => "cloudflare"}
    }
  end

  defp attributes(m, w) do
    compact(%{
      "cloudflare.script_name" => w["scriptName"] || m["service"],
      "cloudflare.script_version.id" => map(w["scriptVersion"])["id"],
      "cloudflare.outcome" => w["outcome"],
      "cloudflare.entrypoint" => w["entrypoint"],
      "cloudflare.ray_id" => m["rayId"],
      "faas.invocation_id" => w["requestId"] || m["requestId"],
      "faas.trigger" => w["eventType"] || m["trigger"],
      "http.response.status_code" => m["statusCode"],
      "url.full" => without_query(m["url"]),
      "exception.message" => m["error"]
    })
  end

  defp body(m, source, w) do
    text = if is_binary(source), do: source
    Enum.find([m["message"], text, m["error"], w["outcome"]], "", &(is_binary(&1) and &1 != ""))
  end

  # what a worker logged as an object
  defp fields(%{} = source), do: source |> Map.delete("message") |> Common.flatten()
  defp fields(_), do: %{}

  defp compact(map), do: Map.reject(map, fn {_, v} -> v in [nil, ""] end)

  defp map(%{} = m), do: m
  defp map(_), do: %{}

  defp time_ns(ns, ms) do
    case is_binary(ns) && Integer.parse(ns) do
      {n, ""} -> n
      _ -> trunc(ms || 0) * 1_000_000
    end
  end

  defp hex(id, digits) when is_binary(id) do
    id = String.downcase(id)
    if String.length(id) == digits and id =~ ~r/\A[0-9a-f]+\z/, do: id
  end

  defp hex(_id, _digits), do: nil

  # a query string may carry a secret
  defp without_query(url) when is_binary(url), do: url |> String.split(["?", "#"]) |> hd()
  defp without_query(_), do: nil
end
