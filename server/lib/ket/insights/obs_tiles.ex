defmodule Ket.Insights.ObsTiles do
  @moduledoc """
  The observability tile kinds of a dashboard (21 §7, #410): `trace_stats`, `trace_list`, `log_volume`,
  `log_stream`, `metric` and `web_vitals`, plus the KRM kinds `node_status` and `top_processes` (26 §16.2, #558). A tile of one of these types holds its query in `config`; Op `obs.tile`
  (`Ket.Obs.Tiles`) answers it under the dashboard's time range. This module is the closed config schema, checked
  when a dashboard is saved.

  Every kind but `web_vitals`, `node_status` and `top_processes` takes `source`: `"all"` (default: Ket's own data
  plus every federated source of the env), `"local"` or one source name of `obs.sources`. String values may hold `${param}` placeholders, filled from
  the dashboard's `variables.params` when the tile runs (an empty value drops that filter).

  | Kind | Config |
  |---|---|
  | `trace_stats` | `service`, `span_name`, `status` (`error`), `min_duration_ms`, `max_duration_ms`, `breakdown` (`none`, `service`, `span_name`, `source`), or `traceql` (a TraceQL metrics query, Ket's data) with a `legend` |
  | `trace_list` | the same filters, `order` (`latest`, `slowest`), `limit` (1..100), or `traceql` (a search) |
  | `log_volume` | `service`, `min_severity` (1..24), `contains`, `breakdown` (`severity`, `service`, `source`, `none`), or `logql` (a LogQL metric query, Ket's data) with a `legend` |
  | `log_stream` | `service`, `min_severity`, `contains`, or `logql` (a LogQL log query); `limit` (1..500) |
  | `metric` | `name`, `matchers` (`[label, op, value]`), `aggregation` (`sum`, `avg`, `min`, `max`, `count`), `by` (labels), or `promql` (Ket's data) with a `legend`, or `queries` (1..10 of `{lang, query, legend?}`, `lang` `promql`, `logql` or `traceql`: several series queries in one chart); `signal: "krm"` reads KRM node metrics (`Ket.Krm.Read`, label `monitor` is the `krm_` id) and also takes `last`, `p95`, and `rate` and `increase` for counters |
  | `web_vitals` | `page` (URL path), `device`, `country` (ISO code) |
  | `node_status` | `monitor` (`krm_` ids or names, `a\|b`), `state`, `label` (`key` or `key=value`): the env's KRM monitors with state and last seen (26 §16.2) |
  | `top_processes` | `monitor`, `by` (`cpu`, `memory`), `limit` (1..50): the latest KRM process points (26 §16.2) |

  Query-language text also takes Grafana's syntax (#560): `$param`, `${param:format}`, `[[param]]` and `$__interval`,
  `$__rate_interval`, `$__range`, `$__auto`; an empty param inside a regex matcher matches everything. `legend` names a
  series from its labels (`{{instance}} {{mode}}`).

  `metric` (with a name, not PromQL, and not `rate` or `increase`), `node_status` and `top_processes` tiles stream on
  a live dashboard (`live_metrics.stream`, 26 §16); the others refresh there at their normal interval.
  """

  alias Ket.Error

  @max_text 4096
  @max_query 16_384
  @langs ~w(promql logql traceql)
  @legend {:str, 1024}
  @source {:str, 200}
  @filters %{
    "source" => @source,
    "service" => {:str, 256},
    "span_name" => {:str, 1024},
    "status" => {:enum, ~w(error)},
    "min_duration_ms" => {:int, 0, 86_400_000},
    "max_duration_ms" => {:int, 0, 86_400_000}
  }
  @logs %{
    "source" => @source,
    "service" => {:str, 256},
    "min_severity" => {:int, 1, 24},
    "contains" => {:str, @max_text}
  }

  @kinds %{
    "trace_stats" => %{
      config:
        Map.merge(@filters, %{
          "breakdown" => {:enum, ~w(none service span_name source)},
          "traceql" => {:str, @max_query},
          "legend" => @legend
        }),
      size: {12, 3}
    },
    "trace_list" => %{
      config:
        Map.merge(@filters, %{
          "order" => {:enum, ~w(latest slowest)},
          "limit" => {:int, 1, 100},
          "traceql" => {:str, @max_query}
        }),
      size: {6, 4}
    },
    "log_volume" => %{
      config:
        Map.merge(@logs, %{
          "breakdown" => {:enum, ~w(severity service source none)},
          "logql" => {:str, @max_query},
          "legend" => @legend
        }),
      size: {6, 3}
    },
    "log_stream" => %{
      config: Map.merge(@logs, %{"limit" => {:int, 1, 500}, "logql" => {:str, @max_query}}),
      size: {6, 4}
    },
    "metric" => %{
      config: %{
        "source" => @source,
        "signal" => {:enum, ~w(otel krm)},
        "name" => {:str, 256},
        "matchers" => :matchers,
        "aggregation" => {:enum, ~w(sum avg min max count last p95 rate increase)},
        "by" => {:strings, 10},
        "promql" => {:str, @max_query},
        "legend" => @legend,
        "queries" => :queries
      },
      size: {6, 3}
    },
    "node_status" => %{
      config: %{
        "monitor" => {:str, 16_384},
        "state" => {:enum, ~w(pending online degraded offline disabled)},
        "label" => {:str, 512}
      },
      size: {12, 2}
    },
    "top_processes" => %{
      config: %{
        "monitor" => {:str, 16_384},
        "by" => {:enum, ~w(cpu memory)},
        "limit" => {:int, 1, 50}
      },
      size: {6, 4}
    },
    "web_vitals" => %{
      config: %{"page" => {:str, 1024}, "device" => {:str, 64}, "country" => {:str, 64}},
      size: {12, 2}
    }
  }
  @types @kinds |> Map.keys() |> Enum.sort()

  @doc "The observability tile types."
  @spec types() :: [String.t()]
  def types, do: @types

  @doc "The default `{w, h}` of tile type `type`."
  @spec size(String.t()) :: {pos_integer(), pos_integer()}
  def size(type), do: @kinds[type].size

  @doc "Whether `config` is a valid config of observability tile type `type`."
  @spec check(String.t(), term()) :: :ok | {:error, Error.t()}
  def check(type, config) when is_map_key(@kinds, type) and is_map(config) do
    spec = @kinds[type].config

    with :ok <- Enum.find_value(config, :ok, fn {k, v} -> field(spec[k], k, v) end) do
      needs(type, config)
    end
  end

  def check(type, _config) when is_map_key(@kinds, type),
    do: bad("a #{type} tile's config is an object")

  def check(_type, _config), do: bad("tile type is one of #{Enum.join(@types, ", ")}")

  defp needs("metric", %{"queries" => [_ | _]} = c) do
    if c["signal"] == "krm" or present?(c["name"]) or present?(c["promql"]),
      do: bad("a metric tile has a metric name, a PromQL query or queries, only one of them"),
      else: :ok
  end

  defp needs("metric", c) do
    krm? = c["signal"] == "krm"

    case {present?(c["name"]), present?(c["promql"])} do
      {true, true} ->
        bad("a metric tile has a metric name or a PromQL query, not both")

      {false, false} ->
        bad("a metric tile needs config.name (a metric), config.promql or config.queries")

      {_, true} when krm? ->
        bad("a node metric tile has a metric name, not a PromQL query")

      _ ->
        if not krm? and c["aggregation"] in ~w(last p95 rate increase),
          do: bad("last, p95, rate and increase are node metric aggregations (signal krm)"),
          else: :ok
    end
  end

  defp needs(type, c) when type in ~w(trace_stats trace_list) do
    if present?(c["traceql"]) and Enum.any?(~w(service span_name status), &present?(c[&1])),
      do: bad("a #{type} tile has filters or a TraceQL query, not both"),
      else: :ok
  end

  defp needs(type, c) when type in ~w(log_volume log_stream) do
    if present?(c["logql"]) and
         (is_integer(c["min_severity"]) or Enum.any?(~w(service contains), &present?(c[&1]))),
       do: bad("a #{type} tile has filters or a LogQL query, not both"),
       else: :ok
  end

  defp needs(_type, _c), do: :ok

  defp present?(v), do: is_binary(v) and String.trim(v) != ""

  defp field(nil, k, _v), do: bad("this tile has no config #{k}")
  defp field(_spec, _k, nil), do: nil
  defp field({:str, max}, _k, v) when is_binary(v) and byte_size(v) <= max, do: nil
  defp field({:str, max}, k, _v), do: bad("#{k} is a string of at most #{max} bytes")
  defp field({:int, lo, hi}, _k, v) when is_integer(v) and v >= lo and v <= hi, do: nil
  defp field({:int, lo, hi}, k, _v), do: bad("#{k} is an integer from #{lo} to #{hi}")
  defp field({:enum, list}, k, v), do: if(v in list, do: nil, else: one_of(k, list))

  defp field({:strings, max}, k, v) do
    if is_list(v) and length(v) <= max and Enum.all?(v, &(is_binary(&1) and byte_size(&1) <= 256)),
      do: nil,
      else: bad("#{k} lists at most #{max} label names")
  end

  defp field(:matchers, k, v) do
    if is_list(v) and length(v) <= 20 and Enum.all?(v, &matcher?/1),
      do: nil,
      else: bad(~s(#{k} lists at most 20 [label, op, value] with op one of = != =~ !~))
  end

  defp field(:queries, k, v) do
    if is_list(v) and length(v) in 1..10 and Enum.all?(v, &query?/1),
      do: nil,
      else:
        bad(
          "#{k} lists 1 to 10 {lang, query, legend?} with lang one of #{Enum.join(@langs, ", ")}"
        )
  end

  defp query?(%{"lang" => lang, "query" => q} = m),
    do:
      map_size(Map.drop(m, ~w(lang query legend))) == 0 and lang in @langs and present?(q) and
        byte_size(q) <= @max_query and
        (m["legend"] == nil or (is_binary(m["legend"]) and byte_size(m["legend"]) <= 1024))

  defp query?(_), do: false

  defp matcher?([l, op, v]),
    do: is_binary(l) and op in ~w(= != =~ !~) and is_binary(v) and byte_size(v) <= 1024

  defp matcher?(_), do: false

  defp one_of(k, list), do: bad("#{k} is one of #{Enum.join(list, ", ")}")

  defp bad(msg), do: {:error, Error.new(:invalid_input, msg)}
end
