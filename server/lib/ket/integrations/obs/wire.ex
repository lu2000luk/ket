defmodule Ket.Integrations.Obs.Wire do
  @moduledoc """
  Vendor formats of the first observability kinds (21 §3.4), both ways, over normalized items
  (`Ket.Integrations.Obs.Otlp`):

    * Zipkin v2 JSON (`zipkin/1`, `from_zipkin/1`): microsecond `timestamp` / `duration`, `localEndpoint`
      `serviceName`, string `tags` (an error span gets `error` and `otel.status_code`), annotations from events.
    * Jaeger query API JSON (`jaeger/1`, `from_jaeger/1`): `data[].spans` with `processes`, `references`
      (`CHILD_OF`, span links as `FOLLOWS_FROM`), typed `tags` and `logs`; the file Jaeger UI opens.
    * Prometheus remote write 1.0 (`remote_write/1`): a `prometheus.WriteRequest` protobuf (series labels sorted,
      `__name__` first by order), snappy block-compressed (`snappy/1`, literal-only blocks, which every snappy
      decoder reads).
    * Loki push JSON (`loki_push/1`): one stream per service and severity.
  """
  import Bitwise

  alias Ket.Integrations.Obs.Otlp

  @kinds %{2 => "SERVER", 3 => "CLIENT", 4 => "PRODUCER", 5 => "CONSUMER"}

  # --- zipkin -------------------------------------------------------------------------------------------------------

  @doc "Normalized spans as a Zipkin v2 JSON span list."
  @spec zipkin([map()]) :: [map()]
  def zipkin(spans) do
    for s <- spans do
      tags = Map.new(s["attributes"] || %{}, fn {k, v} -> {k, scalar(v)} end)

      tags =
        if s["status_code"] == 2,
          do:
            Map.merge(tags, %{"error" => s["status_message"] || "", "otel.status_code" => "ERROR"}),
          else: tags

      %{
        "traceId" => s["trace_id"],
        "id" => s["span_id"],
        "parentId" => s["parent_span_id"],
        "name" => s["name"],
        "kind" => Map.get(@kinds, s["kind"]),
        "timestamp" => div(s["start_ns"], 1000),
        "duration" => max(div((s["end_ns"] || s["start_ns"]) - s["start_ns"], 1000), 1),
        "localEndpoint" => %{"serviceName" => s["service"]},
        "tags" => tags,
        "annotations" =>
          for(
            e <- s["events"] || [],
            do: %{"timestamp" => div(e["time_ns"], 1000), "value" => e["name"]}
          )
      }
      |> Map.reject(fn {_k, v} -> v in [nil, [], %{}] end)
    end
  end

  @doc "A Zipkin v2 span list (or a list of traces) as normalized spans."
  @spec from_zipkin(list()) :: [map()]
  def from_zipkin(list) when is_list(list) do
    for s <- List.flatten(list),
        is_map(s),
        is_binary(s["traceId"]),
        is_binary(s["id"]),
        do: zipkin_span(s)
  end

  def from_zipkin(_), do: []

  defp zipkin_span(s) do
    start = num(s["timestamp"]) * 1000
    tags = map(s["tags"])
    {code, msg} = if Map.has_key?(tags, "error"), do: {2, tags["error"]}, else: {0, ""}

    %{
      "trace_id" => trace_hex(s["traceId"]),
      "span_id" => String.downcase(s["id"]),
      "parent_span_id" => lower(s["parentId"]),
      "name" => text(s["name"]),
      "kind" => kind_of(s["kind"]),
      "status_code" => code,
      "status_message" => msg,
      "service" => service(get_in(s, ["localEndpoint", "serviceName"])),
      "start_ns" => start,
      "end_ns" => start + num(s["duration"]) * 1000,
      "attributes" => Map.drop(tags, ["error", "otel.status_code"]),
      "resource" => %{},
      "events" =>
        for(
          a <- List.wrap(s["annotations"]),
          do: %{"time_ns" => num(a["timestamp"]) * 1000, "name" => a["value"]}
        )
    }
  end

  defp kind_of(k) when is_binary(k),
    do: Enum.find_value(@kinds, 1, fn {n, v} -> if v == k, do: n end)

  defp kind_of(_), do: 1

  # --- jaeger -------------------------------------------------------------------------------------------------------

  @doc """
  Normalized spans as a Jaeger query API reply (`{data: [trace]}`, one trace per trace id, its processes `p1`,
  `p2`, ... per service and resource): what `GET /api/traces/{id}` answers and Jaeger UI's "JSON File" upload
  reads. The span kind, status and message are the `span.kind`, `error`, `otel.status_code` and
  `otel.status_description` tags, as `from_jaeger/1` reads them back.
  """
  @spec jaeger([map()]) :: map()
  def jaeger(spans) do
    traces =
      spans
      |> Enum.group_by(& &1["trace_id"])
      |> Enum.sort_by(fn {_id, ss} -> ss |> Enum.map(& &1["start_ns"]) |> Enum.min() end)
      |> Enum.map(fn {id, ss} -> jaeger_trace(id, Enum.sort_by(ss, & &1["start_ns"])) end)

    %{"data" => traces, "total" => 0, "limit" => 0, "offset" => 0, "errors" => nil}
  end

  defp jaeger_trace(trace_id, spans) do
    procs =
      spans
      |> Enum.map(&{service(&1["service"]), &1["resource"] || %{}})
      |> Enum.uniq()
      |> Enum.with_index(1)
      |> Map.new(fn {proc, i} -> {proc, "p#{i}"} end)

    %{
      "traceID" => trace_id,
      "spans" =>
        Enum.map(spans, &jaeger_out(&1, procs[{service(&1["service"]), &1["resource"] || %{}}])),
      "processes" =>
        Map.new(procs, fn {{svc, res}, pid} ->
          {pid, %{"serviceName" => svc, "tags" => typed_tags(res)}}
        end),
      "warnings" => nil
    }
  end

  defp jaeger_out(s, pid) do
    %{
      "traceID" => s["trace_id"],
      "spanID" => s["span_id"],
      "operationName" => s["name"],
      "references" => references(s),
      "startTime" => div(s["start_ns"], 1000),
      "duration" => max(div((s["end_ns"] || s["start_ns"]) - s["start_ns"], 1000), 0),
      "tags" => typed_tags(span_tags(s)),
      "logs" =>
        for(
          e <- s["events"] || [],
          do: %{
            "timestamp" => div(e["time_ns"], 1000),
            "fields" => typed_tags(Map.put(e["attributes"] || %{}, "event", e["name"]))
          }
        ),
      "processID" => pid,
      "warnings" => nil
    }
  end

  # the attributes plus the kind and status as the tags Jaeger reads
  defp span_tags(s) do
    status =
      if s["status_code"] == 2,
        do: %{
          "error" => true,
          "otel.status_code" => "ERROR",
          "otel.status_description" => blank(s["status_message"])
        },
        else: %{}

    tags = Map.merge(s["attributes"] || %{}, status)

    case Map.get(Otlp.kinds(), s["kind"]) do
      k when k in [nil, "unspecified"] -> tags
      k -> Map.put(tags, "span.kind", k)
    end
  end

  defp references(s) do
    parent =
      if s["parent_span_id"] in [nil, ""],
        do: [],
        else: [ref("CHILD_OF", s["trace_id"], s["parent_span_id"])]

    parent ++ for(l <- s["links"] || [], do: ref("FOLLOWS_FROM", l["trace_id"], l["span_id"]))
  end

  defp ref(type, trace, span), do: %{"refType" => type, "traceID" => trace, "spanID" => span}

  # Jaeger's typed key-values, keys sorted; nil values left out, lists and maps as JSON strings
  defp typed_tags(map) do
    for {k, v} <- Enum.sort(map), v != nil do
      {type, value} =
        cond do
          is_boolean(v) -> {"bool", v}
          is_integer(v) -> {"int64", v}
          is_float(v) -> {"float64", v}
          true -> {"string", scalar(v)}
        end

      %{"key" => to_string(k), "type" => type, "value" => value}
    end
  end

  defp blank(""), do: nil
  defp blank(v), do: v

  @doc "A Jaeger query API reply (`{data: [trace]}`) as normalized spans."
  @spec from_jaeger(map()) :: [map()]
  def from_jaeger(%{"data" => traces}) when is_list(traces) do
    for t <- traces,
        is_map(t),
        procs = map(t["processes"]),
        s <- List.wrap(t["spans"]),
        is_map(s),
        do: jaeger_span(s, map(procs[s["processID"]]))
  end

  def from_jaeger(_), do: []

  defp jaeger_span(s, proc) do
    tags = jaeger_tags(s["tags"])
    start = num(s["startTime"]) * 1000
    refs = List.wrap(s["references"])
    parent = Enum.find_value(refs, &(&1["refType"] == "CHILD_OF" && &1["spanID"]))
    error? = tags["error"] in [true, "true"] or tags["otel.status_code"] == "ERROR"

    %{
      "trace_id" => trace_hex(s["traceID"]),
      "span_id" => String.downcase(text(s["spanID"])),
      "parent_span_id" => lower(parent),
      "name" => text(s["operationName"]),
      "kind" => Otlp.kind_number(tags["span.kind"]),
      "status_code" => if(error?, do: 2, else: 0),
      "status_message" => to_string(tags["otel.status_description"]),
      "service" => service(proc["serviceName"]),
      "start_ns" => start,
      "end_ns" => start + num(s["duration"]) * 1000,
      "attributes" =>
        Map.drop(tags, ~w(span.kind error otel.status_code otel.status_description)),
      "resource" => jaeger_tags(proc["tags"]),
      "events" => Enum.map(List.wrap(s["logs"]), &jaeger_event/1)
    }
  end

  defp jaeger_event(l) do
    fields = jaeger_tags(l["fields"])

    %{
      "time_ns" => num(l["timestamp"]) * 1000,
      "name" => to_string(fields["event"] || "log"),
      "attributes" => Map.delete(fields, "event")
    }
  end

  defp jaeger_tags(list) when is_list(list),
    do: Map.new(list, fn t -> {to_string(t["key"]), t["value"]} end)

  defp jaeger_tags(_), do: %{}

  defp trace_hex(id), do: id |> text() |> String.downcase() |> String.pad_leading(32, "0")

  defp lower(nil), do: nil
  defp lower(s), do: String.downcase(s)

  defp text(nil), do: ""
  defp text(v), do: v

  defp num(n) when is_number(n), do: n
  defp num(_), do: 0

  defp map(%{} = m), do: m
  defp map(_), do: %{}

  defp service(nil), do: "unknown_service"
  defp service(s), do: s

  # --- prometheus remote write --------------------------------------------------------------------------------------

  @doc """
  Normalized points as a snappy-compressed `prometheus.WriteRequest` (remote write 1.0): one time series per
  (name, labels), the service as `job` when the labels have none, samples in time order.
  """
  @spec remote_write([map()]) :: binary()
  def remote_write(points), do: points |> write_request() |> snappy()

  @doc "The uncompressed `WriteRequest` protobuf of normalized points."
  @spec write_request([map()]) :: binary()
  def write_request(points) do
    points
    |> Enum.group_by(fn p ->
      labels = Map.put_new(p["labels"] || %{}, "job", p["service"] || "ket")
      [{"__name__", prom_name(p["name"])} | Enum.sort(labels)]
    end)
    |> Enum.sort()
    |> Enum.map_join(fn {labels, ps} ->
      ls = Enum.map_join(labels, fn {k, v} -> field(1, field(1, k) <> field(2, to_string(v))) end)

      ss =
        ps
        |> Enum.sort_by(& &1["ts_ms"])
        |> Enum.map_join(fn p ->
          field(2, <<9, p["value"] * 1.0::little-float-64>> <> <<16>> <> varint(p["ts_ms"]))
        end)

      field(1, ls <> ss)
    end)
  end

  @doc "A metric name with the characters Prometheus refuses as `_`."
  def prom_name(name), do: String.replace(to_string(name), ~r/[^a-zA-Z0-9_:]/, "_")

  # length-delimited field `n`
  defp field(n, bin), do: <<n <<< 3 ||| 2>> <> varint(byte_size(bin)) <> bin

  defp varint(n) when n < 128, do: <<n>>
  defp varint(n), do: <<1::1, band(n, 127)::7>> <> varint(bsr(n, 7))

  @doc "A snappy block of `data` (raw format, literals only, 64 KiB each)."
  @spec snappy(binary()) :: binary()
  def snappy(data), do: varint(byte_size(data)) <> literals(data)

  defp literals(<<>>), do: <<>>

  defp literals(data) do
    n = min(byte_size(data), 65_536)
    <<chunk::binary-size(^n), rest::binary>> = data
    literal_tag(n - 1) <> chunk <> literals(rest)
  end

  defp literal_tag(l) when l < 60, do: <<l <<< 2>>
  defp literal_tag(l) when l < 256, do: <<60 <<< 2, l>>
  defp literal_tag(l), do: <<61 <<< 2, l::little-16>>

  @doc "Decodes a literal-only snappy block (tests and golden checks)."
  @spec unsnappy(binary()) :: binary()
  def unsnappy(data) do
    {_len, rest} = read_varint(data, 0, 0)
    read_literals(rest, [])
  end

  defp read_varint(<<1::1, v::7, rest::binary>>, shift, acc),
    do: read_varint(rest, shift + 7, acc + bsl(v, shift))

  defp read_varint(<<0::1, v::7, rest::binary>>, shift, acc), do: {acc + bsl(v, shift), rest}

  defp read_literals(<<>>, acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()

  defp read_literals(<<tag, rest::binary>>, acc) do
    {len, rest} =
      case bsr(tag, 2) do
        60 -> with <<l, r::binary>> <- rest, do: {l + 1, r}
        61 -> with <<l::little-16, r::binary>> <- rest, do: {l + 1, r}
        l -> {l + 1, rest}
      end

    <<chunk::binary-size(^len), rest::binary>> = rest
    read_literals(rest, [chunk | acc])
  end

  # --- loki push ----------------------------------------------------------------------------------------------------

  @doc "Normalized log records as a Loki push request (`POST /loki/api/v1/push`)."
  @spec loki_push([map()]) :: map()
  def loki_push(records) do
    streams =
      records
      |> Enum.group_by(&{&1["service"], &1["severity_text"] || ""})
      |> Enum.sort()
      |> Enum.map(fn {{service, level}, rs} ->
        labels = %{"service_name" => service || "unknown_service"}

        labels =
          if level != "", do: Map.put(labels, "level", String.downcase(level)), else: labels

        %{
          "stream" => labels,
          "values" =>
            for r <- Enum.sort_by(rs, & &1["time_ns"]) do
              meta =
                %{"trace_id" => r["trace_id"], "span_id" => r["span_id"]}
                |> Map.reject(fn {_k, v} -> v in [nil, ""] end)

              if meta == %{},
                do: [Integer.to_string(r["time_ns"]), r["body"] || ""],
                else: [Integer.to_string(r["time_ns"]), r["body"] || "", meta]
            end
        }
      end)

    %{"streams" => streams}
  end

  defp scalar(v) when is_binary(v), do: v
  defp scalar(v) when is_number(v) or is_boolean(v), do: to_string(v)
  defp scalar(v), do: Jason.encode!(v)
end
