defmodule Ket.Integrations.Obs.ElasticAPM.Docs do
  @moduledoc """
  Elasticsearch documents of kind `elastic_apm` as normalized items (`Ket.Integrations.Obs.Otlp`). A document is read
  as one level of dotted names (`_source` may nest them or not), in either shape:

    * ECS, written by APM Server: `trace.id`, `transaction.*` or `span.*`, durations in µs, `timestamp.us`,
      `event.outcome`, attributes as `labels.*` and `numeric_labels.*`, and metrics as top-level fields.
    * OpenTelemetry data streams: `trace_id`, `span_id`, `duration` in ns, `status.code`, `attributes.*`,
      `resource.attributes.*`, `body.text`, `metrics.*`.
  """
  alias Ket.Integrations.Obs.{Common, Otlp}

  # ECS fields that describe where the data came from
  @resource ~w(service. host. container. kubernetes. cloud. process. agent.)
  # fields that are the item itself, or how Elastic stored it
  @own ~w(@timestamp transaction.id transaction.name transaction.sampled transaction.representative_count span.id
    span.name span.kind span.links span.representative_count message log.level _doc_count trace_id span_id
    parent_span_id name kind duration links start_timestamp observed_timestamp trace_state trace_flags unit)
  @own_prefixes ~w(timestamp. trace. parent. transaction.duration. span.duration. processor. observer. data_stream.
    ecs. event. metricset. status. severity_ body. dropped_ scope. metrics.)
  @named ~w(labels. numeric_labels. attributes.)

  @doc "A trace document as a span, nil without ids."
  def span(hit) do
    f = flat(hit)
    trace_id = Otlp.hex(f["trace.id"] || f["trace_id"])
    span_id = Otlp.hex(f["span_id"] || f["span.id"] || f["transaction.id"])
    if trace_id && span_id, do: span(f, trace_id, span_id)
  end

  defp span(f, trace_id, span_id) do
    {resource, attributes} = split(f)
    start = time(f)

    %{
      "trace_id" => trace_id,
      "span_id" => span_id,
      "parent_span_id" => Otlp.hex(f["parent_span_id"] || f["parent.id"]),
      "name" => f["name"] || f["span.name"] || f["transaction.name"],
      "kind" => kind(f),
      "status_code" => status(f["status.code"] || f["event.outcome"]),
      "status_message" => f["status.message"],
      "service" => service(f),
      "start_ns" => start,
      "end_ns" => start + duration(f),
      "attributes" => attributes,
      "resource" => resource,
      # Elastic stores span events as log documents
      "events" => [],
      "links" => Enum.flat_map(List.wrap(f["links"] || f["span.links"]), &link/1)
    }
  end

  # a transaction is work the service received, unless its span kind says otherwise
  defp kind(f) do
    case f["kind"] || f["span.kind"] do
      k when is_binary(k) -> Otlp.kind_number(k)
      _ -> if f["transaction.name"] && !f["span.name"], do: 2, else: 1
    end
  end

  defp status(s) when s in ["Error", "failure"], do: 2
  defp status("Ok"), do: 1
  defp status(_), do: 0

  defp duration(%{"duration" => ns}) when is_number(ns), do: trunc(ns)

  defp duration(f) do
    case f["span.duration.us"] || f["transaction.duration.us"] do
      us when is_number(us) -> trunc(us * 1000)
      _ -> 0
    end
  end

  defp link(%{} = l) do
    l = Common.flatten(l)

    case {Otlp.hex(l["trace_id"] || l["trace.id"]), Otlp.hex(l["span_id"] || l["span.id"])} do
      {t, s} when is_binary(t) and is_binary(s) ->
        [%{"trace_id" => t, "span_id" => s, "attributes" => prefixed(l, "attributes.")}]

      _ ->
        []
    end
  end

  defp link(_), do: []

  @doc "A log document as a log record."
  def log(hit) do
    f = flat(hit)
    {resource, attributes} = split(f)
    text = f["severity_text"] || f["log.level"] || ""

    %{
      "time_ns" => time(f),
      "service" => service(f),
      "severity_number" => Otlp.int(f["severity_number"]) || Common.severity_number(text),
      "severity_text" => text,
      "body" => body(f),
      "trace_id" => Otlp.hex(f["trace.id"] || f["trace_id"]),
      "span_id" => Otlp.hex(f["span_id"] || f["span.id"] || f["transaction.id"]),
      "attributes" => attributes,
      "resource" => resource
    }
  end

  defp body(f) do
    case f["body.text"] || f["message"] do
      nil ->
        structured = prefixed(f, "body.structured.")
        if structured == %{}, do: "", else: Jason.encode!(structured)

      v ->
        Common.text(v)
    end
  end

  @doc "The points of a metric document for the metrics in `names`; a histogram gives `_count` and `_sum`."
  def points(hit, names) do
    f = flat(hit)
    # the document's other fields are other metrics, so only named labels count
    labels = Map.new(named(f), fn {k, v} -> {k, Common.text(v)} end)

    for name <- names, {suffix, value} <- values(f, name) do
      %{
        "name" => name <> suffix,
        "service" => service(f),
        "labels" => labels,
        "unit" => f["unit"] || "",
        "ts_ms" => div(time(f), 1_000_000),
        "value" => value * 1.0
      }
    end
  end

  defp values(f, name),
    do: value(f, "metrics." <> name) || value(f, name) || []

  defp value(f, key) do
    counts = f[key <> ".counts"]
    values = f[key <> ".values"]
    summary = {f[key <> ".value_count"], f[key <> ".sum"]}

    cond do
      is_number(f[key]) -> [{"", f[key]}]
      is_list(counts) and is_list(values) -> histogram(counts, values)
      match?({n, s} when is_number(n) and is_number(s), summary) -> count_sum(summary)
      true -> nil
    end
  end

  defp histogram(counts, values) do
    sum = counts |> Enum.zip(values) |> Enum.map(fn {c, v} -> c * v end) |> Enum.sum()
    count_sum({Enum.sum(counts), sum})
  end

  defp count_sum({count, sum}), do: [{"_count", count}, {"_sum", sum}]

  # --- fields -------------------------------------------------------------------------------------------------------

  defp flat(%{"_source" => %{} = source}), do: Common.flatten(source)
  defp flat(_hit), do: %{}

  defp service(f),
    do: f["service.name"] || f["resource.attributes.service.name"] || "unknown_service"

  defp split(f) do
    {resource, rest} = Enum.split_with(f, fn {k, _} -> String.starts_with?(k, @resource) end)
    rest = Map.new(rest)

    ecs = Map.new(resource, fn {k, v} -> {resource_name(k), v} end)
    otel = prefixed(rest, "resource.attributes.")

    other =
      Map.reject(rest, fn {k, _} ->
        k in @own or String.starts_with?(k, ["resource." | @named] ++ @own_prefixes)
      end)

    {ecs |> Map.merge(otel) |> Map.delete("service.name"), Map.merge(other, named(rest))}
  end

  defp named(f), do: Enum.reduce(@named, %{}, &Map.merge(&2, prefixed(f, &1)))

  defp resource_name("service.environment"), do: "deployment.environment.name"
  defp resource_name(k), do: k

  defp prefixed(f, prefix),
    do:
      for(
        {k, v} <- f,
        String.starts_with?(k, prefix),
        into: %{},
        do: {String.replace_prefix(k, prefix, ""), v}
      )

  # APM Server keeps µs beside a millisecond @timestamp; OpenTelemetry streams write RFC 3339 or "epoch_ms.fraction"
  defp time(%{"timestamp.us" => us}) when is_integer(us), do: us * 1000

  defp time(%{"@timestamp" => ms}) when is_integer(ms), do: ms * 1_000_000

  defp time(%{"@timestamp" => t}) when is_binary(t) do
    case Regex.run(~r/\A(\d{10,16})(?:\.(\d{1,6})\d*)?\z/, t) do
      [_, ms] -> String.to_integer(ms) * 1_000_000
      [_, ms, f] -> String.to_integer(ms <> String.pad_trailing(f, 6, "0"))
      nil -> Common.iso_ns(t) || 0
    end
  end

  defp time(_), do: 0
end
