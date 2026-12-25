defmodule Ket.Otel.Forward.Item do
  @moduledoc """
  One span, log record or metric point on its way to a destination (21 §5.2): `new/2` builds it from a WAL entry (or
  a stored row in the same shape), `request/2` the OTLP/JSON export request of a batch, `size/1` its approximate
  encoded size.

  `raw?` items hold the content as received (the entry's `fwd.raw`, kept while a rule of the environment forwards
  without the PII policy); the others what the policy left. Not kept by Ket and so not forwarded: exemplars, scope
  attributes and schema URLs.

  For a Ket peer (21 §9.4) also analytics events (`event/2`) and incidents (`alert/2`): their attributes are the
  event's properties and the incident's labels, `request/2` lists them as the peer takes them.
  """

  alias Ket.Ingest.Portable
  alias Ket.Otel.Read

  @type t :: map()

  @doc "The item of a WAL entry `{kind, columns}`; `raw?`: without the env's PII policy."
  @spec new({atom(), map()}, boolean()) :: t()
  def new({:event, %{json: e} = c}, _raw?) do
    user = e["app_user_id"] || e["anonymous_id"] || ""

    Map.merge(plain("events", c), %{
      name: e["event"],
      time_ns: e["ts"] * 1_000_000,
      attrs: e["properties"] || %{},
      user: user,
      # one user's events are sampled together
      trace_id: user
    })
  end

  def new({:alert, %{json: a} = c}, _raw?),
    do:
      Map.merge(plain("alerts", c), %{
        name: a["title"],
        time_ns: c.at_ms * 1_000_000,
        attrs: a["labels"] || %{},
        body: a["summary"] || "",
        trace_id: a["id"]
      })

  def new({kind, c}, raw?) do
    fwd = Map.merge(%{raw: %{}, via: []}, c[:fwd] || %{})
    raw = if raw?, do: fwd.raw, else: %{}

    kind
    |> more(c, fwd, raw)
    |> Map.merge(%{
      signal: signal(kind),
      service: c.service_name,
      attrs: raw[:attrs] || fwd[:attrs] || decode(c.attrs, %{}),
      resource: raw[:resource] || decode(c.resource_attrs, %{}),
      scope: {Map.get(c, :scope_name, ""), Map.get(c, :scope_version, "")},
      trace_id: Map.get(c, :trace_id, ""),
      flags: Map.get(c, :flags, 0),
      source: Map.get(c, :source, "otlp"),
      via: fwd.via,
      c: c
    })
  end

  defp plain(signal, c),
    do: %{
      signal: signal,
      service: "",
      error?: false,
      resource: %{},
      scope: {"", ""},
      flags: 0,
      user: "",
      source: c.source,
      via: c.fwd.via,
      c: c
    }

  @doc """
  The entry of a WAL event `{event, columns}`: pulled when an integration imported it or a peer pushed it (`$peer`),
  `via` the environments it was in (`$peer_via`).
  """
  @spec event({tuple(), map()}) :: {:event, map()}
  def event({_ev, cols} = wal), do: wal |> Portable.from_wal() |> event(cols[:event_source])

  @doc "The entry of a JSON event (`Ket.Ingest.Portable`) stored with `source` (nil: an SDK's)."
  @spec event(map(), String.t() | nil) :: {:event, map()}
  def event(json, source) do
    props = json["properties"] || %{}

    int =
      with id when is_binary(id) <- props["$import_integration"],
           {:ok, bin} <- Ket.ID.decode(id, "int"),
           do: bin,
           else: (_ -> nil)

    via = if is_list(props["$peer_via"]), do: props["$peer_via"], else: []

    {:event,
     %{
       json: json,
       source: source || "sdk",
       pulled: source not in [nil, "sdk"] or is_map_key(props, "$peer"),
       integration_id: int,
       fwd: %{via: Enum.filter(via, &is_binary/1)}
     }}
  end

  @doc "The entry of an incident's transition: the JSON a peer takes (`peering.alerts_push`) and its time."
  @spec alert(map(), integer()) :: {:alert, map()}
  def alert(json, at_ms),
    do:
      {:alert,
       %{
         json: json,
         at_ms: at_ms,
         source: "ket",
         # an incident a peer pushed here, or another tool opened, is like a pulled item
         pulled: json["source"] not in ["ket_rule", "crash_rule"],
         integration_id: nil,
         fwd: %{via: []}
       }}

  defp more(:otel_span, c, _fwd, raw),
    do: %{
      name: c.name,
      time_ns: c.start_ns,
      error?: c.status_code == 2,
      status_message: raw[:status_message] || c.status_message,
      events: raw[:events] || decode(c.events, []),
      links: raw[:links] || decode(c.links, [])
    }

  defp more(:otel_log, c, fwd, raw),
    do: %{
      name: c.event_name,
      time_ns: c.time_ns,
      error?: c.severity_number >= 17,
      body: raw[:body] || fwd[:body] || c.body
    }

  defp more(:otel_metric, c, fwd, _raw),
    do: %{
      name: c.name,
      time_ns: fwd[:time_ns] || c.ts * 1_000_000,
      start_ns: fwd[:start_ns] || c.start_ts * 1_000_000,
      error?: false,
      # the series the point belonged to before any rule changed it
      series: {c.series_hash, c.resource_attrs}
    }

  defp signal(:otel_span), do: "traces"
  defp signal(:otel_log), do: "logs"
  defp signal(:otel_metric), do: "metrics"

  defp decode(v, _default) when is_map(v) or is_list(v), do: v

  defp decode(s, default) when is_binary(s) do
    case Jason.decode(s) do
      {:ok, v} when is_map(v) or is_list(v) -> v
      _ -> default
    end
  end

  defp decode(_, default), do: default

  @doc "The KEX context of a rule's filter (`Ket.Otel.Forward.Rule.vars/0`)."
  @spec vars(t()) :: map()
  def vars(%{c: c} = i) do
    Map.merge(signal_vars(i, c), %{
      "signal" => i.signal,
      "service" => i.service,
      "name" => i.name,
      "status" => status(i),
      "trace_id" => i.trace_id,
      "sampled" => rem(i.flags, 2) == 1,
      "source" => i.source,
      "user" => i[:user] || "",
      "resource" => flatten(i.resource)
    })
  end

  @no_vars %{
    "kind" => "",
    "duration_ms" => 0,
    "severity" => 0,
    "severity_text" => "",
    "body" => "",
    "metric" => %{"kind" => "", "unit" => ""}
  }

  defp signal_vars(%{signal: "traces"} = i, c),
    do:
      %{
        @no_vars
        | "kind" => Read.kinds()[c.kind] || "unspecified",
          "duration_ms" => c.duration_ns / 1_000_000
      }
      |> Map.put("attrs", flatten(i.attrs))

  defp signal_vars(%{signal: "logs"} = i, c),
    do:
      %{
        @no_vars
        | "severity" => c.severity_number,
          "severity_text" => c.severity_text,
          "body" => text(i.body)
      }
      |> Map.put("attrs", flatten(i.attrs))

  defp signal_vars(%{signal: "events"} = i, _c), do: Map.put(@no_vars, "attrs", flatten(i.attrs))

  @severities %{"info" => 9, "warning" => 13, "error" => 17, "critical" => 21}

  defp signal_vars(%{signal: "alerts"} = i, %{json: a}),
    do:
      Map.merge(@no_vars, %{
        "kind" => a["status"],
        "severity" => @severities[a["severity"]] || 0,
        "severity_text" => a["severity"] || "",
        "body" => i.body,
        "attrs" => flatten(i.attrs)
      })

  # stored metric attributes are text: a filter sees the same values in a preview and in the pipeline
  defp signal_vars(%{signal: "metrics"} = i, c),
    do:
      Map.merge(@no_vars, %{
        "metric" => %{"kind" => c.kind, "unit" => c.unit},
        "attrs" => Map.new(i.attrs, fn {k, v} -> {k, text(v)} end)
      })

  @doc "A span's status name; empty for logs and metrics."
  def status(%{signal: "traces", c: %{status_code: 1}}), do: "ok"
  def status(%{signal: "traces", c: %{status_code: 2}}), do: "error"
  def status(%{signal: "traces"}), do: "unset"
  def status(_), do: ""

  defp text(v) when is_binary(v), do: v
  defp text(v), do: Jason.encode!(v)

  # a structured attribute also under its dotted keys: `attrs.user.plan` finds `{"user": {"plan": …}}`
  defp flatten(m) do
    Enum.reduce(m, m, fn
      {k, %{} = v}, acc ->
        v |> flatten() |> Map.new(fn {j, x} -> {k <> "." <> j, x} end) |> Map.merge(acc)

      _, acc ->
        acc
    end)
  end

  @doc "The approximate size of the item in an uncompressed OTLP/JSON request (an upper bound for protobuf)."
  @spec size(t()) :: pos_integer()
  def size(%{signal: s, c: c}) when s in ["events", "alerts"], do: 200 + bytes(c.json)

  def size(i) do
    extra =
      case i.signal do
        "traces" ->
          bytes(i.events) + bytes(i.links) + byte_size(i.status_message)

        "logs" ->
          bytes(i.body)

        "metrics" ->
          24 * (length(i.c.bucket_counts) + length(i.c.bucket_bounds) + length(i.c.quantiles) * 2)
      end

    400 + byte_size(i.name) + bytes(i.attrs) + bytes(i.resource) + extra
  end

  defp bytes(s) when is_binary(s), do: byte_size(s) + 20
  defp bytes(%{} = m), do: Enum.reduce(m, 0, fn {k, v}, n -> n + byte_size(k) + 24 + bytes(v) end)
  defp bytes(l) when is_list(l), do: Enum.reduce(l, 24, &(bytes(&1) + &2))
  defp bytes(_), do: 40

  # --- OTLP/JSON ----------------------------------------------------------------------------------------------------

  @doc """
  The OTLP/JSON export request of `items`, all of `signal`. `%{"events" | "alerts" => [JSON]}` for those (only a peer
  takes them).
  """
  @spec request(String.t(), [t()]) :: map()
  def request("events", items),
    do: %{"events" => for(i <- items, do: Map.put(i.c.json, "properties", i.attrs))}

  def request("alerts", items),
    do: %{
      "alerts" =>
        for(i <- items, do: i.c.json |> Map.put("labels", i.attrs) |> Map.delete("source"))
    }

  def request(signal, items) do
    {resources, scopes, list} =
      case signal do
        "traces" -> {"resourceSpans", "scopeSpans", "spans"}
        "logs" -> {"resourceLogs", "scopeLogs", "logRecords"}
        "metrics" -> {"resourceMetrics", "scopeMetrics", "metrics"}
      end

    %{
      resources =>
        for {resource, of_resource} <- grouped(items, & &1.resource) do
          %{
            "resource" => %{"attributes" => kv(resource)},
            scopes =>
              for {{name, version}, of_scope} <- grouped(of_resource, & &1.scope) do
                %{
                  "scope" => %{"name" => name, "version" => version},
                  list => encode(signal, of_scope)
                }
              end
          }
        end
    }
  end

  # in the order of each group's first item
  defp grouped(items, fun) do
    groups = Enum.group_by(items, fun)
    items |> Enum.map(fun) |> Enum.uniq() |> Enum.map(&{&1, groups[&1]})
  end

  defp encode("traces", items), do: Enum.map(items, &span/1)
  defp encode("logs", items), do: Enum.map(items, &log/1)

  defp encode("metrics", items) do
    for {{name, unit, kind, temporality, monotonic}, points} <-
          grouped(items, &{&1.name, &1.c.unit, &1.c.kind, &1.c.temporality, &1.c.monotonic}) do
      {field, data} = data(kind, temporality, monotonic)

      %{
        "name" => name,
        "unit" => unit,
        field => Map.put(data, "dataPoints", Enum.map(points, &point/1))
      }
    end
  end

  defp data("sum", t, m),
    do: {"sum", %{"aggregationTemporality" => t, "isMonotonic" => m == 1}}

  defp data("histogram", t, _), do: {"histogram", %{"aggregationTemporality" => t}}

  defp data("exp_histogram", t, _),
    do: {"exponentialHistogram", %{"aggregationTemporality" => t}}

  defp data("summary", _, _), do: {"summary", %{}}
  defp data(_gauge, _, _), do: {"gauge", %{}}

  defp span(%{c: c} = i) do
    %{
      "traceId" => c.trace_id,
      "spanId" => c.span_id,
      "parentSpanId" => c.parent_span_id,
      "traceState" => c.trace_state,
      "flags" => c.flags,
      "name" => c.name,
      "kind" => c.kind,
      "startTimeUnixNano" => Integer.to_string(c.start_ns),
      "endTimeUnixNano" => Integer.to_string(c.start_ns + c.duration_ns),
      "attributes" => kv(i.attrs),
      "droppedAttributesCount" => c.dropped,
      "events" => Enum.map(i.events, &span_event/1),
      "links" =>
        for(%{"trace_id" => t, "span_id" => s} = l <- i.links, t != "" and s != "", do: link(l)),
      "status" => %{"code" => c.status_code, "message" => i.status_message}
    }
  end

  defp span_event(e) do
    %{
      "timeUnixNano" => Integer.to_string(e["time_ns"] || 0),
      "name" => e["name"] || "",
      "attributes" => kv(e["attributes"] || %{}),
      "droppedAttributesCount" => e["dropped"] || 0
    }
  end

  defp link(l) do
    %{
      "traceId" => l["trace_id"],
      "spanId" => l["span_id"],
      "traceState" => l["trace_state"] || "",
      "attributes" => kv(l["attributes"] || %{}),
      "droppedAttributesCount" => l["dropped"] || 0
    }
  end

  defp log(%{c: c} = i) do
    Map.merge(
      %{
        "timeUnixNano" => Integer.to_string(c.time_ns),
        "observedTimeUnixNano" => Integer.to_string(c.observed_ts * 1_000_000),
        "severityNumber" => c.severity_number,
        "severityText" => c.severity_text,
        "body" => any(i.body),
        "attributes" => kv(i.attrs),
        "droppedAttributesCount" => c.dropped,
        "flags" => c.flags,
        "traceId" => c.trace_id,
        "spanId" => c.span_id
      },
      if(c.event_name == "", do: %{}, else: %{"eventName" => c.event_name})
    )
  end

  defp point(%{c: c} = i) do
    Map.merge(
      %{
        "attributes" => kv(i.attrs),
        "startTimeUnixNano" => Integer.to_string(i.start_ns),
        "timeUnixNano" => Integer.to_string(i.time_ns),
        "flags" => c.flags
      },
      values(c.kind, c)
    )
  end

  defp values(kind, c) when kind in ["histogram", "exp_histogram"] do
    # Ket stores an absent min and max as 0
    bounds = if c.min == 0 and c.max == 0, do: %{}, else: %{"min" => c.min, "max" => c.max}

    %{"count" => Integer.to_string(c.count), "sum" => c.sum}
    |> Map.merge(bounds)
    |> Map.merge(buckets(kind, c))
  end

  defp values("summary", c),
    do: %{
      "count" => Integer.to_string(c.count),
      "sum" => c.sum,
      "quantileValues" =>
        Enum.zip_with(c.quantiles, c.quantile_values, &%{"quantile" => &1, "value" => &2})
    }

  defp values(_, c), do: %{"asDouble" => c.value}

  defp buckets("histogram", c),
    do: %{"bucketCounts" => strings(c.bucket_counts), "explicitBounds" => c.bucket_bounds}

  defp buckets("exp_histogram", c),
    do: %{
      "scale" => c.exp_scale,
      "zeroCount" => Integer.to_string(c.exp_zero_count),
      "positive" => %{"offset" => c.exp_offset, "bucketCounts" => strings(c.bucket_counts)},
      "negative" => %{
        "offset" => c.exp_negative_offset,
        "bucketCounts" => strings(c.exp_negative_counts)
      }
    }

  defp strings(ints), do: Enum.map(ints, &Integer.to_string/1)

  @doc "A map of attributes as an OTLP/JSON `KeyValue` list, by key."
  @spec kv(map()) :: [map()]
  def kv(m), do: for({k, v} <- Enum.sort(m), do: %{"key" => k, "value" => any(v)})

  defp any(nil), do: %{}
  defp any(b) when is_boolean(b), do: %{"boolValue" => b}
  defp any(s) when is_binary(s), do: %{"stringValue" => s}
  defp any(i) when is_integer(i), do: %{"intValue" => Integer.to_string(i)}
  defp any(f) when is_float(f), do: %{"doubleValue" => f}
  defp any(l) when is_list(l), do: %{"arrayValue" => %{"values" => Enum.map(l, &any/1)}}
  defp any(%{} = m), do: %{"kvlistValue" => %{"values" => kv(m)}}
end
