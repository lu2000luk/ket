defmodule Ket.Obs.LogQL.Streams do
  @moduledoc """
  The three log stream sources of the Loki API (21 §5.3.3) and how a stored row becomes a log entry:

    * `:logs`, `otel_logs`: labels `service_name`, `severity_text`, `level` (the severity name), `trace_id`,
      `event_name`, `source` (`krm` for KRM's logs, 26 §15.4, which also carry `ket_krm_monitor` and `host_name`)
      and every resource and log attribute with characters outside `[A-Za-z0-9_]` as `_` (log
      attributes win over resource attributes); the line is the body
    * `:events` (`{__ket__="events"}`), product events: labels `event`, `source` (the `$source` property), `lib`,
      `os`, `browser`, `device_type`, `country_code`; the line is JSON of `event`, `distinct_id` and `properties`
    * `:requests` (`{__ket__="requests"}`), kept request traces: labels `type`, `method`, `route`, `status`,
      `source`, `error_code`, `model`, `provider`, `node`; the line is JSON of the request summary

  `material/1` is the SQL a row reads (label sources, then the line's), `label_sql/2` one label's value as SQL
  (`''` when absent, as the decoded labels omit it), `entry/4` decodes a row read as `[ts_ms, ns | material]`.
  Without pii:read the identity attributes and the project's PII-tagged keys read `[masked]`: in labels, in the
  event properties and the request's `distinct_id`, `ip` and `user_agent`.
  """

  alias Ket.Obs.LogQL.Pipeline
  alias Ket.Otel.Read

  @masked "[masked]"
  @logs_base ~w(service_name severity_text level trace_id event_name source)
  @events_labels ~w(event source lib os browser device_type country_code)
  @requests_labels ~w(type method route status source error_code model provider node)

  @doc "The sources and their tables."
  def table(:logs), do: "otel_logs"
  def table(:events), do: "events"
  def table(:requests), do: "request_traces"

  @doc "The fixed label names of a source (attribute labels of `:logs` come from the data)."
  def base_labels(:logs), do: @logs_base
  def base_labels(:events), do: @events_labels
  def base_labels(:requests), do: @requests_labels

  @doc "The SQL of the line, when the store can filter it (only `:logs`: the other lines are built here)."
  def line_sql(:logs), do: "body"
  def line_sql(_source), do: nil

  @doc "The row columns after `ts_ms, ns`: the label sources, then what the line needs."
  @spec material(atom()) :: [String.t()]
  def material(:logs),
    do:
      ~w(service_name severity_number severity_text trace_id event_name source resource_attrs attrs body)

  def material(:events),
    do:
      ["event", json("$source")] ++
        [
          "lib",
          "os",
          "browser",
          "device_type",
          "country_code",
          "distinct_id",
          "toString(uuid)",
          "toJSONString(properties)"
        ]

  def material(:requests),
    do:
      [
        "type",
        "method",
        "route",
        "toString(status)",
        "source",
        "error_code",
        "model",
        "provider",
        "node"
      ] ++
        [
          "toString(request_id)",
          "trace_id",
          "toString(duration_us)",
          "toString(bytes_in)",
          "toString(bytes_out)"
        ] ++
        ["ip", "user_agent", "distinct_id", "keep_reason"]

  @doc "The columns that name a stream (the label sources of `material/1`): the GROUP BY of a counting query."
  @spec stream_columns(atom()) :: [String.t()]
  def stream_columns(:logs), do: Enum.take(material(:logs), 8)
  def stream_columns(:events), do: Enum.take(material(:events), 7)
  def stream_columns(:requests), do: Enum.take(material(:requests), 9)

  defp json(key), do: Ket.Analytics.dialect().json_scalar("toJSONString(properties)", key)

  @doc "The SQL of one label's value (`''` when the row does not have it)."
  @spec label_sql(atom(), String.t()) :: String.t()
  def label_sql(:logs, "service_name"), do: "service_name"
  def label_sql(:logs, "level"), do: level_sql()
  def label_sql(:logs, "trace_id"), do: "trace_id"
  def label_sql(:logs, "event_name"), do: "event_name"
  def label_sql(:logs, "source"), do: "source"

  def label_sql(:logs, "severity_text"),
    do: Ket.Analytics.dialect().if_("severity_text != ''", "severity_text", level_sql())

  def label_sql(:logs, l), do: attr_sql(l)
  def label_sql(:events, "source"), do: json("$source")
  def label_sql(:events, l) when l in @events_labels, do: l
  def label_sql(:requests, "status"), do: "toString(status)"
  def label_sql(:requests, l) when l in @requests_labels, do: l
  def label_sql(_source, _l), do: "''"

  # the label of `http.method` is `http_method`: the key as written or with every `_` as `.` (`gen_ai.` is one name),
  # log attributes first
  defp attr_sql(l) do
    d = Ket.Analytics.dialect()
    dotted = l |> String.replace("_", ".") |> String.replace_prefix("gen.ai.", "gen_ai.")
    keys = Enum.uniq([l, dotted])
    exprs = for col <- ["attrs", "resource_attrs"], k <- keys, do: d.json_scalar(col, k)

    exprs
    |> Enum.reverse()
    |> Enum.reduce(fn e, acc -> d.if_("#{e} != ''", e, acc) end)
  end

  defp level_sql do
    d = Ket.Analytics.dialect()

    d.multi_if([
      "severity_number BETWEEN 1 AND 4",
      "'trace'",
      "severity_number BETWEEN 5 AND 8",
      "'debug'",
      "severity_number BETWEEN 9 AND 12",
      "'info'",
      "severity_number BETWEEN 13 AND 16",
      "'warn'",
      "severity_number BETWEEN 17 AND 20",
      "'error'",
      "severity_number BETWEEN 21 AND 24",
      "'fatal'",
      "severity_text = ''",
      "'unspecified'",
      d.lower("severity_text")
    ])
  end

  @doc "Label names masked for the caller: the masked attribute keys as labels."
  @spec masked_labels(MapSet.t()) :: MapSet.t()
  def masked_labels(keys), do: MapSet.new(keys, &Pipeline.sanitize/1)

  @doc """
  A row `[ts_ms, ns | material]` as `%{ts, ns, line, labels, value: nil}`; `masked` is the set of masked
  attribute keys (empty with pii:read).
  """
  @spec entry(atom(), list(), MapSet.t()) :: map()
  def entry(source, [ts, ns | rest], masked) do
    {labels, line} = decode(source, rest, masked)
    %{ts: to_int(ts), ns: to_int(ns), line: line, labels: labels, value: nil}
  end

  @doc "The labels of a stream from its `stream_columns/1` values."
  @spec labels(atom(), list(), MapSet.t()) :: map()
  def labels(source, cols, masked), do: source |> decode(cols, masked) |> elem(0)

  defp decode(:logs, [svc, sev, sev_text, tid, event, source | rest], masked) do
    {res, attrs, body} =
      case rest do
        [res, attrs, body] -> {res, attrs, body}
        [res, attrs] -> {res, attrs, ""}
      end

    level = Read.severity(to_int(sev), sev_text)

    base = %{
      "service_name" => svc,
      "severity_text" => if(sev_text in ["", nil], do: level, else: sev_text),
      "level" => level,
      "trace_id" => tid,
      "event_name" => event,
      "source" => source
    }

    attrs = Map.merge(attr_labels(res, masked), attr_labels(attrs, masked))
    {base |> Map.merge(attrs) |> compact(), body}
  end

  defp decode(:events, [event, source, lib, os, browser, device, country | rest], masked) do
    labels =
      compact(%{
        "event" => event,
        "source" => source,
        "lib" => lib,
        "os" => os,
        "browser" => browser,
        "device_type" => device,
        "country_code" => country
      })

    {labels, event_line(event, rest, masked)}
  end

  defp decode(
         :requests,
         [type, method, route, status, source, code, model, provider, node | rest],
         masked
       ) do
    labels =
      compact(%{
        "type" => type,
        "method" => method,
        "route" => route,
        "status" => to_string(status),
        "source" => source,
        "error_code" => code,
        "model" => model,
        "provider" => provider,
        "node" => node
      })

    {labels, request_line(labels, rest, masked)}
  end

  defp event_line(_event, [], _masked), do: ""

  defp event_line(event, [distinct, uuid, props], masked) do
    props = decode_json(props)

    props =
      if MapSet.size(masked) == 0,
        do: props,
        else:
          Map.new(props, fn {k, v} -> {k, if(MapSet.member?(masked, k), do: @masked, else: v)} end)

    distinct = if MapSet.size(masked) == 0, do: distinct, else: @masked
    Jason.encode!(%{event: event, uuid: uuid, distinct_id: distinct, properties: props})
  end

  defp request_line(_labels, [], _masked), do: ""

  defp request_line(labels, [rid, tid, dur, bin, bout, ip, ua, distinct, keep], masked) do
    hide? = MapSet.size(masked) > 0

    Jason.encode!(
      Map.merge(labels, %{
        "request_id" => request_id(rid),
        "trace_id" => tid,
        "duration_ms" => to_int(dur) / 1000,
        "bytes_in" => to_int(bin),
        "bytes_out" => to_int(bout),
        "ip" => if(hide? and ip != "", do: @masked, else: ip),
        "user_agent" => if(hide? and ua != "", do: @masked, else: ua),
        "distinct_id" => if(hide? and distinct != "", do: @masked, else: distinct),
        "keep_reason" => keep
      })
    )
  end

  defp request_id(uuid) do
    case Ecto.UUID.dump(uuid) do
      {:ok, bin} -> Ket.ID.encode("req", bin)
      :error -> uuid
    end
  end

  defp attr_labels(text, masked) do
    for {k, v} <- decode_json(text), into: %{} do
      {Pipeline.sanitize(k), if(MapSet.member?(masked, k), do: @masked, else: Pipeline.scalar(v))}
    end
  end

  defp decode_json(text) when is_binary(text) and text != "" do
    case Jason.decode(text) do
      {:ok, %{} = m} -> m
      _ -> %{}
    end
  end

  defp decode_json(_text), do: %{}

  defp compact(labels), do: Map.reject(labels, fn {_k, v} -> v in ["", nil] end)

  defp to_int(n) when is_integer(n), do: n
  defp to_int(n) when is_float(n), do: trunc(n)

  defp to_int(s) when is_binary(s) do
    case Integer.parse(s) do
      {n, _} -> n
      :error -> 0
    end
  end

  defp to_int(_), do: 0
end
