defmodule Ket.Integrations.Obs.ElasticAPM do
  @moduledoc """
  Kind `elastic_apm` (21 §3.3–§3.4, #398; Elastic Observability, self-managed or Cloud): reads Elasticsearch
  (`base_url`) with `POST /_search` over a point in time and `search_after`, on configurable index patterns. Export is
  OTLP/HTTP protobuf (Elastic takes no OTLP/JSON) to `export_endpoint`: APM Server (`:8200`) or the managed OTLP
  endpoint. Auth: an API key (`Authorization: ApiKey …`), or a user and password for reads; an APM Server secret
  token can take the API key's place for export.

  Two document shapes are read (`Ket.Integrations.Obs.ElasticAPM.Docs`): the APM Server's ECS documents
  (`traces-apm*`: `transaction.*`, `span.*`, `labels.*`) and the OpenTelemetry data streams (`traces-*.otel-*`:
  `span_id`, `attributes.*`). Queries use ECS names, which the OpenTelemetry streams answer as aliases.
  """
  @behaviour Ket.Integrations.Kind
  @behaviour Ket.Integrations.Obs

  alias Ket.Integrations.Obs
  alias Ket.Integrations.Obs.{Common, ElasticAPM.Docs, Prometheus}
  alias Ket.Obs.Query

  @all ~w(traces logs metrics)
  @vendor_page 1000
  @range %{"page_size" => 10_000, "max_range_s" => 86_400}
  @names 1000
  @max_series 500
  @keep_alive "1m"
  @indices %{
    "traces" => {"traces_index", "traces-apm*,traces-*.otel-*"},
    "logs" => {"logs_index", "logs-*"},
    "metrics" => {"metrics_index", "metrics-apm*,metrics-*.otel-*"}
  }
  # µs on APM Server's documents, ns on OpenTelemetry streams
  @durations ~w(transaction.duration.us span.duration.us duration)
  @numeric "double,float,half_float,scaled_float,long,integer,short,histogram,exponential_histogram,aggregate_metric_double"

  @matrix %{
    "push" => Obs.row(@all),
    "pull" => Obs.row(@all, @range),
    "federated" => Obs.row(@all, %{"page_size" => 10_000}),
    "backfill" => Obs.row(@all, @range),
    "export" => Obs.row(@all, %{"format" => "otlp_protobuf"}),
    "verify" => []
  }

  @impl Ket.Integrations.Kind
  def meta,
    do: %{
      title: "Elastic Observability",
      category: :observability,
      description:
        "Traces, logs and metrics pulled, backfilled and searched live from Elasticsearch; Ket's data sent to Elastic APM by OTLP.",
      docs: "docs/admin/integrations/open-source-observability.md"
    }

  @impl Ket.Integrations.Kind
  def config_schema do
    indices =
      for {signal, {key, default}} <- @indices, into: %{} do
        {key,
         Common.text_setting(
           "#{String.capitalize(signal)} index",
           "An index pattern, comma-separated",
           pattern: "^[a-z0-9_.,*:-]+$",
           default: default,
           maxLength: 1024
         )}
      end

    Common.config_schema(
      __MODULE__,
      "https://elasticsearch:9200",
      Prometheus.config_properties()
      |> Map.take(["metric_selectors"])
      |> put_in(
        ["metric_selectors", "description"],
        "Metric names, e.g. http.server.request.duration"
      )
      |> Map.merge(indices)
      |> Map.merge(Common.lookback_property())
      |> Map.merge(%{
        "tenant" => nil,
        "bearer_token" => nil,
        "username" => Common.text_setting("User", "Instead of an API key", secret: true),
        "password" => Common.text_setting("Password", "", secret: true, maxLength: 4096),
        "api_key" =>
          Common.text_setting("API key", "The encoded key, or id:key",
            secret: true,
            maxLength: 4096
          ),
        "secret_token" =>
          Common.text_setting("APM secret token", "For sending data without an API key",
            secret: true
          ),
        "export_endpoint" =>
          Common.text_setting(
            "Export endpoint",
            "APM Server, e.g. https://apm:8200, or the managed OTLP endpoint",
            format: "uri"
          ),
        "export_anonymous" => %{
          "type" => "boolean",
          "title" => "Send without a key",
          "default" => false,
          "description" => "For an APM Server that takes data without authentication"
        }
      })
    )
  end

  @impl Ket.Integrations.Kind
  def capabilities, do: Obs.capabilities(@matrix)

  @impl Ket.Integrations.Kind
  def test(inst, _opts) do
    case ping(inst) do
      {:ok, _} -> {:ok, %{"traces_index" => "ok"}}
      {:rate_limited, _} -> {:ok, %{"rate_limited" => true}}
      failure -> Common.failed(failure)
    end
  end

  @impl Ket.Integrations.Kind
  def health(inst, _opts) do
    case ping(inst) do
      {:ok, _} -> :ok
      {:rate_limited, _} -> :ok
      failure -> Common.failed(failure)
    end
  end

  defp ping(inst), do: direct(inst, "traces", %{"size" => 0, "terminate_after" => 1})

  @impl Ket.Integrations.Kind
  def sync(inst, args, opts), do: Obs.sync(__MODULE__, inst, args, opts)

  @impl Ket.Integrations.Obs
  def matrix, do: @matrix

  @impl Ket.Integrations.Obs
  def push_guide(inst, _opts) do
    endpoint = (inst && inst.config["export_endpoint"]) || "https://<apm-server-host>:8200"

    Common.otlp_guide("elastic", endpoint, [{"Authorization", "ApiKey <ELASTIC_API_KEY>"}], [
      "APM Server with a secret token takes \"Bearer <token>\" instead of the API key.",
      "Elastic receives OTLP as protobuf only (the exporter's default) and prefers delta metrics.",
      "APM Server is a fan-out point only through a Collector in front."
    ])
  end

  @impl Ket.Integrations.Obs
  def pull(inst, req, _opts), do: page(inst, req)

  @impl Ket.Integrations.Obs
  def backfill(inst, req, _opts), do: page(inst, req)

  @impl Ket.Integrations.Obs
  def encode(inst, signal, req) do
    c = inst.credentials || %{}

    headers =
      cond do
        is_binary(c["secret_token"]) -> [{"authorization", "Bearer " <> c["secret_token"]}]
        is_binary(c["api_key"]) -> [{"authorization", api_key(c["api_key"])}]
        true -> []
      end

    # the base URL is Elasticsearch, and its user never goes to APM Server
    cond do
      inst.config["export_endpoint"] in [nil, ""] ->
        {:error, "export_endpoint is not set: use APM Server's URL or the managed OTLP endpoint"}

      headers == [] and inst.config["export_anonymous"] != true ->
        {:error,
         "api_key or secret_token is not set: APM Server needs one to receive data (username and password only read " <>
           "Elasticsearch). For a server without authentication set export_anonymous"}

      true ->
        Common.otlp_wire(inst, signal, req, "", headers: headers, auth: false, protobuf: true)
    end
  end

  # --- client -------------------------------------------------------------------------------------------------------

  defp request(inst, method, path, opts) do
    headers =
      case (inst.credentials || %{})["api_key"] do
        k when is_binary(k) -> %{"Authorization" => api_key(k)}
        _ -> %{}
      end

    Common.request(inst, method, path, Keyword.put(opts, :headers, headers))
  end

  defp api_key(k), do: "ApiKey " <> if(k =~ ":", do: Base.encode64(k), else: k)

  # `,`, `*` and `:` encoded: the pattern is one path segment
  defp index(inst, signal) do
    {key, default} = @indices[signal]
    URI.encode(inst.config[key] || default, &URI.char_unreserved?/1)
  end

  # one search without a point in time (aggregations, checks); no matching index is an empty answer
  defp direct(inst, signal, body) do
    path = index(inst, signal) <> "/_search"
    request(inst, "POST", path, json: body, query: %{"ignore_unavailable" => true})
  end

  # the documents matching `filter`, oldest ("asc") or newest ("desc") first, or the largest `field` first
  # (`{:longest, field}`): a point in time kept open for this read, then closed
  defp read(inst, signal, filter, limit, order) do
    with {:ok, pit} <- open(inst, signal) do
      result =
        Common.collect(limit, @vendor_page, {pit, nil}, &search(inst, filter, order, &1, &2))

      # best effort: an unclosed one ends by itself after @keep_alive
      request(inst, "DELETE", "_pit", json: %{"id" => pit})
      documents(result, signal)
    end
  end

  defp open(inst, signal) do
    query = %{"keep_alive" => @keep_alive, "ignore_unavailable" => true}

    case request(inst, "POST", index(inst, signal) <> "/_pit", query: query) do
      {:ok, %{"id" => id}} -> {:ok, id}
      {:ok, _} -> {:error, "the reply is not an Elasticsearch point in time"}
      failure -> failure
    end
  end

  defp search(inst, filter, order, {pit, last}, size) do
    body = %{
      "size" => size,
      "query" => %{"bool" => %{"filter" => filter}},
      "pit" => %{"id" => pit, "keep_alive" => @keep_alive},
      "sort" => [sort(order), %{"_shard_doc" => "asc"}],
      "track_total_hits" => false
    }

    body = if last, do: Map.put(body, "search_after", last), else: body

    case request(inst, "POST", "_search", json: body) do
      {:ok, %{"hits" => %{"hits" => hits}} = reply} ->
        # a search may answer a newer id for the same point in time
        next = {reply["pit_id"] || pit, List.last(hits)["sort"]}
        {:ok, hits, if(length(hits) >= size, do: next)}

      {:ok, _} ->
        {:error, "the reply is not an Elasticsearch search result"}

      failure ->
        failure
    end
  end

  defp sort({:longest, field}),
    do: %{field => %{"order" => "desc", "unmapped_type" => "long"}}

  # date and date_nanos indices sort together only as one type
  defp sort(order), do: %{"@timestamp" => %{"order" => order, "numeric_type" => "date_nanos"}}

  defp documents({:ok, hits, more?}, "metrics"), do: {:ok, hits, more?}

  defp documents({:ok, hits, more?}, signal) do
    read = if signal == "traces", do: &Docs.span/1, else: &Docs.log/1
    {:ok, hits |> Enum.map(read) |> Enum.reject(&is_nil/1), more?}
  end

  defp documents(failure, _signal), do: failure

  # --- pages --------------------------------------------------------------------------------------------------------

  defp page(inst, %{signal: "metrics", from_ms: from, to_ms: to, limit: limit}) do
    case inst.config["metric_selectors"] || [] do
      [] ->
        Common.page(inst, "metrics", [], false)

      names ->
        filter = [range(from, to), any(Enum.flat_map(names, &exists/1)) | services(inst)]

        with {:ok, hits, more?} <- read(inst, "metrics", filter, limit, "asc"),
             do: Common.page(inst, "metrics", Enum.flat_map(hits, &Docs.points(&1, names)), more?)
    end
  end

  defp page(inst, %{signal: signal, from_ms: from, to_ms: to, limit: limit}) do
    with {:ok, items, more?} <-
           read(inst, signal, [range(from, to) | services(inst)], limit, "asc"),
         do: Common.page(inst, signal, items, more?)
  end

  # --- filters ------------------------------------------------------------------------------------------------------

  defp range(from, to),
    do: %{
      "range" => %{"@timestamp" => %{"gte" => from, "lt" => to, "format" => "epoch_millis"}}
    }

  defp term(field, value), do: %{"term" => %{field => value}}
  defp terms(field, values), do: %{"terms" => %{field => values}}
  defp any(clauses), do: %{"bool" => %{"should" => clauses, "minimum_should_match" => 1}}
  defp none(clause), do: %{"bool" => %{"must_not" => [clause]}}

  defp services(inst) do
    {only, except} = Common.service_lists(inst)

    if(only == [], do: [], else: [terms("service.name", only)]) ++
      if except == [], do: [], else: [none(terms("service.name", except))]
  end

  # OpenTelemetry streams keep metrics under `metrics.`
  defp exists(name), do: for(f <- [name, "metrics." <> name], do: %{"exists" => %{"field" => f}})

  # APM Server turns an attribute into a label (dots as underscores), OpenTelemetry streams keep it in `attributes`
  defp attribute({k, v}) do
    any(
      for f <- [
            k,
            "labels." <> String.replace(k, ".", "_"),
            "attributes." <> k,
            "resource.attributes." <> k
          ],
          do: term(f, v)
    )
  end

  # --- normalized queries -------------------------------------------------------------------------------------------

  @impl Ket.Integrations.Kind
  def query(inst, %Query.TraceGet{trace_id: id} = q, _opts) do
    {from, to} = Common.trace_window(inst, q)

    case read(inst, "traces", [term("trace.id", id), range(from, to)], 10_000, "asc") do
      {:ok, spans, _more?} -> Common.trace_result(spans)
      failure -> Common.query_failed(failure)
    end
  end

  def query(inst, %Query.TraceSearch{} = q, _opts) do
    filter =
      [
        q.service && term("service.name", q.service),
        q.span_name &&
          any(for f <- ["span.name", "transaction.name", "name"], do: term(f, q.span_name)),
        q.status && status(q.status)
      ]
      |> Enum.reject(&is_nil/1)
      |> Kernel.++([range(q.from_ms, q.to_ms) | Enum.map(q.attributes, &attribute/1)])

    Common.search_traces(
      q,
      fn
        n, :newest -> read(inst, "traces", filter, n, "desc")
        n, :longest -> longest(inst, filter, n)
      end,
      fn ids, from, to, n ->
        read(inst, "traces", [range(from, to), terms("trace.id", ids)], n, "asc")
      end
    )
  end

  def query(inst, %Query.LogSearch{} = q, _opts) do
    filter =
      [
        q.services != [] && terms("service.name", q.services),
        q.trace_id && term("trace.id", q.trace_id),
        # a phrase of whole words narrows the read; the exact text, the pattern and the level are checked after
        q.contains && %{"match_phrase" => %{"message" => q.contains}}
      ]
      |> Enum.filter(&is_map/1)
      |> Kernel.++(Enum.map(q.attributes, &attribute/1))

    checked? = q.contains || q.regex || q.min_severity || q.max_severity
    limit = if checked?, do: 10_000, else: q.limit
    order = if q.direction == "forward", do: "asc", else: "desc"

    inst
    |> read("logs", [range(q.from_ms, q.to_ms) | filter], limit, order)
    |> Common.log_result(q)
  end

  # an average (or `aggregation`) of the samples per step; without one, one series per service
  def query(inst, %Query.MetricRange{} = q, _opts) do
    by = if q.aggregation, do: q.by, else: ["service.name"]
    agg = if q.aggregation in [nil, "avg"], do: "avg", else: q.aggregation
    agg = if agg == "count", do: "value_count", else: agg

    with {:ok, matchers} <- matchers(q.matchers) do
      histogram = %{
        "date_histogram" => %{
          "field" => "@timestamp",
          "fixed_interval" => "#{q.step_s}s",
          "min_doc_count" => 1
        },
        "aggs" => %{"value" => %{agg => %{"field" => q.name}}}
      }

      body = %{
        "size" => 0,
        "query" => %{
          "bool" => %{"filter" => [range(q.from_ms, q.to_ms), any(exists(q.name)) | matchers]}
        },
        "aggs" => aggs(by, histogram)
      }

      case direct(inst, "metrics", body) do
        {:ok, %{"aggregations" => aggs}} -> {:ok, series(aggs, by, q)}
        # no index matched
        {:ok, _} -> {:ok, %{"series" => []}}
        failure -> Common.query_failed(failure)
      end
    end
  end

  def query(inst, %Query.Labels{signal: signal, name: name}, _opts)
      when is_nil(name) or name == "__name__" do
    metric? = name == "__name__" and signal == "metrics"

    params = %{
      "fields" => "*",
      "ignore_unavailable" => true,
      "include_empty_fields" => false,
      "types" => if(metric?, do: @numeric, else: "keyword,boolean")
    }

    case request(inst, "GET", index(inst, signal) <> "/_field_caps", query: params) do
      {:ok, body} ->
        names = body["fields"] |> Kernel.||(%{}) |> Map.keys() |> names(metric?)
        {:ok, %{if(metric?, do: "values", else: "names") => names}}

      failure ->
        Common.query_failed(failure)
    end
  end

  def query(inst, %Query.Labels{signal: signal, name: name} = q, _opts) do
    body = %{
      "size" => 0,
      "query" => %{"bool" => %{"filter" => [range(q.from_ms, q.to_ms)]}},
      "aggs" => %{"values" => %{"terms" => %{"field" => field(name), "size" => @names}}}
    }

    case direct(inst, signal, body) do
      {:ok, reply} ->
        buckets = get_in(reply, ["aggregations", "values", "buckets"]) || []
        {:ok, %{"values" => Enum.map(buckets, &Common.text(&1["key_as_string"] || &1["key"]))}}

      failure ->
        Common.query_failed(failure)
    end
  end

  def query(_inst, _q, _opts),
    do: {:error, "elastic_apm answers normalized queries (Ket.Obs.Query)"}

  # one read per duration field: they do not compare
  defp longest(inst, filter, n) do
    Enum.reduce_while(@durations, {:ok, [], false}, fn field, {:ok, acc, more?} ->
      filter = [%{"exists" => %{"field" => field}} | filter]

      case read(inst, "traces", filter, n, {:longest, field}) do
        {:ok, spans, m?} -> {:cont, {:ok, acc ++ spans, more? or m?}}
        failure -> {:halt, failure}
      end
    end)
  end

  defp status("error"), do: any([term("event.outcome", "failure"), term("status.code", "Error")])
  defp status("ok"), do: any([term("event.outcome", "success"), term("status.code", "Ok")])

  defp status(_unset),
    do:
      none(any([terms("event.outcome", ~w(success failure)), terms("status.code", ~w(Ok Error))]))

  defp field(name) when name in ["service_name", "job"], do: "service.name"
  defp field(name), do: name

  # regular expressions of Lucene are anchored, like PromQL's
  defp matchers(list) do
    Enum.reduce_while(list, {:ok, []}, fn
      {"__name__", _, _}, _acc ->
        {:halt, {:error, "match the metric with name, not a __name__ matcher"}}

      {k, op, v}, {:ok, acc} ->
        clause =
          if op in ["=", "!="], do: term(field(k), v), else: %{"regexp" => %{field(k) => v}}

        {:cont, {:ok, [if(op in ["=", "=~"], do: clause, else: none(clause)) | acc]}}
    end)
  end

  defp aggs([], histogram), do: %{"t" => histogram}

  defp aggs(by, histogram) do
    group =
      case Enum.map(by, &%{"field" => field(&1)}) do
        [one] -> %{"terms" => Map.put(one, "size", @max_series)}
        many -> %{"multi_terms" => %{"terms" => many, "size" => @max_series}}
      end

    %{"series" => Map.put(group, "aggs", %{"t" => histogram})}
  end

  defp series(%{"series" => %{"buckets" => buckets} = group}, by, q) do
    series =
      for b <- buckets do
        labels =
          by |> Enum.zip(List.wrap(b["key"])) |> Map.new(fn {k, v} -> {k, Common.text(v)} end)

        labels = if q.aggregation, do: labels, else: Map.put(labels, "__name__", q.name)
        %{"labels" => labels, "points" => points(b["t"])}
      end

    %{"series" => series, "partial" => (group["sum_other_doc_count"] || 0) > 0}
  end

  defp series(%{"t" => t}, _by, _q),
    do: %{"series" => [%{"labels" => %{}, "points" => points(t)}]}

  defp points(t),
    do: for(b <- t["buckets"], v = b["value"]["value"], is_number(v), do: [b["key"], v * 1.0])

  defp names(fields, metric?) do
    fields
    |> Enum.reject(&String.starts_with?(&1, "_"))
    |> then(fn l ->
      if metric?, do: Enum.map(l, &String.replace_prefix(&1, "metrics.", "")), else: l
    end)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.take(@names)
  end
end
