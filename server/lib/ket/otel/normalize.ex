defmodule Ket.Otel.Normalize do
  @moduledoc """
  Turns a decoded OTLP request (`Ket.Otel.Decode`, protobuf or JSON shape) into WAL entries `{:otel_span |
  :otel_log | :otel_metric, columns}` with every column of `otel_spans`, `otel_logs` or `otel_metrics` (12 §6.2):

    * ids as lowercase hex; a span without a valid (non-zero) trace or span id, or without a start time, and a data
      point without a time are rejected; a log record keeps an invalid link as `''` and takes its observed time or
      the receive time when it has no time
    * attributes, span events and links within the env's limits (`Ket.Otel.Settings`): the rest are dropped and
      counted in `dropped`, strings are cut to `max_attribute_value_bytes` (log bodies to `max_log_body_bytes`),
      nesting past 8 levels becomes null; NaN and infinities become null (attributes) or 0 (metric values)
    * linking (02 §8.1): `ket.distinct_id`, `user.id` or `enduser.id` (an app user) else `ket.anonymous_id`, from
      the item's attributes then its resource's, give `user_id` and `distinct_id`; `session.id` /
      `ket.session_id` (a UUID) gives `session_id`. Ids are read before the PII policy runs.
    * the env's PII policy (`:event_props` rules) over attributes, events, links, status messages and log bodies;
      a `drop_event` finding rejects the item; items of a subject under DSR suppression are rejected
    * items past `max_items` are rejected; the result counts every item (`items`, for the rate limiter), the
      rejected ones and why (`reasons`)

  With `ctx.forward` (`%{raw, via}`: the env forwards telemetry, `Ket.Otel.Forward`, 21 §5.2) every entry's columns
  also hold `fwd`, which the analytics batchers ignore: `via` (the installs it came through), what the columns do
  not keep (typed metric attributes, nanosecond times, a structured log body) and, when a rule forwards without the
  PII policy and the policy changed the item, its content as received (`raw`).

  A metric data point's series is (name, service, sorted attributes): `series_hash` is the first 8 bytes of their
  SHA-256. Exemplars are not stored.
  """

  alias Ket.Compliance.{PII, Suppression}
  alias Ket.Otel.Decode

  @max_depth 8
  @max_key_bytes 256
  @max_name_bytes 1024
  @zero <<0::128>>
  @app_keys ~w(ket.distinct_id user.id enduser.id)
  @anon_keys ~w(ket.anonymous_id)
  @session_keys ~w(session.id ket.session_id)
  @reasons %{
    invalid_id: "spans without a valid trace or span id",
    invalid_timestamp: "items without a valid timestamp",
    too_many_items: "items over the per-request limit",
    pii_dropped: "items dropped by the PII policy",
    dsr_suppressed: "items of erased subjects",
    push_filter: "items the share's push filter leaves out",
    invalid_metric: "data points of a metric without a name"
  }

  @keys ~w(resource_spans resource_logs resource_metrics resource attributes dropped_attributes_count scope_spans
    scope_logs scope_metrics scope name version spans log_records metrics trace_id span_id parent_span_id
    trace_state flags kind start_time_unix_nano end_time_unix_nano events links status message code
    dropped_events_count dropped_links_count time_unix_nano observed_time_unix_nano severity_number severity_text
    body event_name unit data_points aggregation_temporality is_monotonic count sum min max bucket_counts
    explicit_bounds scale zero_count positive negative offset quantile_values quantile value key values)a
  @camel Map.new(@keys, fn k ->
           [h | t] = k |> Atom.to_string() |> String.split("_")
           {k, Enum.join([h | Enum.map(t, &String.capitalize/1)])}
         end)
  # senders that name JSON fields as the proto does (snake_case) are read too (28 §5.1)
  @snake Map.new(@keys, &{&1, Atom.to_string(&1)})
  @any_json [
    {"stringValue", :string_value},
    {"boolValue", :bool_value},
    {"intValue", :int_value},
    {"doubleValue", :double_value},
    {"arrayValue", :array_value},
    {"kvlistValue", :kvlist_value},
    {"bytesValue", :bytes_value},
    {"string_value", :string_value},
    {"bool_value", :bool_value},
    {"int_value", :int_value},
    {"double_value", :double_value},
    {"array_value", :array_value},
    {"kvlist_value", :kvlist_value},
    {"bytes_value", :bytes_value}
  ]
  @metric_json [
    {"gauge", :gauge},
    {"sum", :sum},
    {"histogram", :histogram},
    {"exponentialHistogram", :exponential_histogram},
    {"exponential_histogram", :exponential_histogram},
    {"summary", :summary}
  ]
  @metric_kinds %{
    gauge: "gauge",
    sum: "sum",
    histogram: "histogram",
    exponential_histogram: "exp_histogram",
    summary: "summary"
  }
  @point_defaults %{
    value: 0.0,
    count: 0,
    sum: 0.0,
    min: 0.0,
    max: 0.0,
    bucket_bounds: [],
    bucket_counts: [],
    exp_scale: 0,
    exp_zero_count: 0,
    exp_offset: 0,
    exp_negative_offset: 0,
    exp_negative_counts: [],
    quantiles: [],
    quantile_values: []
  }

  @type result :: %{
          entries: [{:otel_span | :otel_log | :otel_metric, map()}],
          items: non_neg_integer(),
          rejected: non_neg_integer(),
          reasons: %{atom() => non_neg_integer()}
        }

  @doc "The text of a rejection reason in `partial_success.error_message`."
  @spec reason(atom()) :: String.t()
  def reason(code), do: Map.get(@reasons, code, to_string(code))

  @doc """
  Normalizes a decoded request. `ctx`: `env_id`, `format` (`:proto | :json`), `verified` (1 for a secret key),
  `policy` (the env's PII policy), `settings` (`Ket.Otel.Settings.effective/1`), `retention`
  (`%{otel: days, otel_metrics: days}`), `now_ms`.
  """
  @spec run(Ket.Otel.signal(), map(), map()) :: result()
  def run(signal, msg, ctx) do
    ctx = Map.put_new(ctx, :forward, nil)
    {res_key, scope_key, items_key} = keys(signal)
    acc = %{entries: [], items: 0, rejected: 0, reasons: %{}}

    acc =
      Enum.reduce(list(g(msg, res_key)), acc, fn r, acc ->
        res = resource(g(r, :resource), ctx)

        Enum.reduce(list(g(r, scope_key)), acc, fn s, acc ->
          sc = scope(g(s, :scope))

          Enum.reduce(list(g(s, items_key)), acc, &item(signal, &1, res, sc, ctx, &2))
        end)
      end)

    %{acc | entries: Enum.reverse(acc.entries)}
  end

  defp keys(:traces), do: {:resource_spans, :scope_spans, :spans}
  defp keys(:logs), do: {:resource_logs, :scope_logs, :log_records}
  defp keys(:metrics), do: {:resource_metrics, :scope_metrics, :metrics}

  defp item(:metrics, m, res, sc, ctx, acc) do
    name = str(g(m, :name), @max_key_bytes)
    {kind, d} = metric_data(m)

    metric = %{
      name: name,
      kind: Map.fetch!(@metric_kinds, kind),
      unit: str(g(m, :unit), 64),
      temporality: Decode.enum(:temporality, g(d, :aggregation_temporality)),
      monotonic: if(g(d, :is_monotonic) == true, do: 1, else: 0)
    }

    Enum.reduce(list(g(d, :data_points)), acc, fn p, acc ->
      count(acc, ctx, fn -> point(kind, p, metric, res, sc, ctx) end)
    end)
  end

  defp item(:traces, s, res, sc, ctx, acc), do: count(acc, ctx, fn -> span(s, res, sc, ctx) end)
  defp item(:logs, l, res, sc, ctx, acc), do: count(acc, ctx, fn -> log(l, res, sc, ctx) end)

  defp count(acc, ctx, fun) do
    acc = %{acc | items: acc.items + 1}

    result =
      if acc.items > ctx.settings["max_items"], do: {:error, :too_many_items}, else: fun.()

    case result do
      {:ok, entry} ->
        %{acc | entries: [entry | acc.entries]}

      {:error, code} ->
        %{acc | rejected: acc.rejected + 1, reasons: Map.update(acc.reasons, code, 1, &(&1 + 1))}
    end
  end

  ## resource and scope

  defp resource(r, ctx) do
    {raw, dropped} = attrs(g(r, :attributes), ctx)
    {scrubbed, findings} = scrub(raw, ctx)

    service =
      case raw["service.name"] do
        # "ket" is reserved for Ket's own telemetry (Ket.Traces.Store, `Ket.Otel.store/3`); clients cannot write into
        # it
        "ket" when not is_map_key(ctx, :own) -> "ket (client)"
        s when is_binary(s) and s != "" -> str(s, @max_key_bytes)
        _ -> "unknown_service"
      end

    %{
      raw: raw,
      json: json(scrubbed),
      service: service,
      dropped: dropped + uint(g(r, :dropped_attributes_count)),
      drop?: PII.drop_event?(findings),
      found?: findings != []
    }
  end

  # the forwarder's mark (see the moduledoc)
  defp mark(cols, %{forward: nil}, _res, _found?, _kept, _raw), do: cols

  defp mark(cols, %{forward: f}, res, found?, kept, raw) do
    fwd = Map.put(kept, :via, f.via)

    fwd =
      if f.raw and (found? or res.found?),
        do: Map.put(fwd, :raw, Map.put(raw, :resource, res.raw)),
        else: fwd

    Map.put(cols, :fwd, fwd)
  end

  defp scope(s),
    do: %{name: str(g(s, :name), @max_key_bytes), version: str(g(s, :version), @max_key_bytes)}

  ## spans

  defp span(s, res, sc, ctx) do
    trace = id(g(s, :trace_id), 16, ctx.format)
    span = id(g(s, :span_id), 8, ctx.format)
    start = uint(g(s, :start_time_unix_nano))

    cond do
      trace in [:invalid, ""] or span in [:invalid, ""] -> {:error, :invalid_id}
      start == 0 -> {:error, :invalid_timestamp}
      true -> span(s, trace, span, start, res, sc, ctx)
    end
  end

  defp span(s, trace, span, start, res, sc, ctx) do
    stop = max(uint(g(s, :end_time_unix_nano)), start)
    {raw, dropped} = attrs(g(s, :attributes), ctx)
    {raw_events, ev_dropped} = events(g(s, :events), ctx)
    {raw_links, l_dropped} = links(g(s, :links), ctx)
    status = g(s, :status)
    raw_message = str(g(status, :message), 4096)
    {scrubbed, f1} = scrub(raw, ctx)

    {%{"e" => events, "l" => links, "m" => message}, f2} =
      scrub(%{"e" => raw_events, "l" => raw_links, "m" => raw_message}, ctx)

    as_sent = %{
      attrs: raw,
      events: raw_events,
      links: raw_links,
      status_message: raw_message
    }

    with {:ok, who} <- subject(raw, res, div(start, 1_000_000), f1 ++ f2, ctx) do
      {:ok,
       {:otel_span,
        Map.merge(who, %{
          service_name: res.service,
          ts: div(start, 1_000_000),
          end_ts: div(stop, 1_000_000),
          start_ns: start,
          duration_ns: stop - start,
          trace_id: trace,
          span_id: span,
          parent_span_id: parent(id(g(s, :parent_span_id), 8, ctx.format)),
          trace_state: str(g(s, :trace_state), 1024),
          flags: u32(g(s, :flags)),
          name: str(g(s, :name), @max_name_bytes),
          kind: Decode.enum(:kind, g(s, :kind)),
          status_code: Decode.enum(:status, g(status, :code)),
          status_message: message,
          scope_name: sc.name,
          scope_version: sc.version,
          resource_attrs: res.json,
          attrs: json(scrubbed),
          events: json(events),
          links: json(links),
          dropped:
            u32(
              dropped + ev_dropped + l_dropped + uint(g(s, :dropped_attributes_count)) +
                uint(g(s, :dropped_events_count)) + uint(g(s, :dropped_links_count))
            ),
          retention_days: ctx.retention.otel
        })
        |> mark(ctx, res, f1 ++ f2 != [], %{}, as_sent)}}
    end
  end

  defp parent(id) when is_binary(id), do: id
  defp parent(:invalid), do: ""

  defp events(list, ctx) do
    {keep, rest} = Enum.split(list(list), ctx.settings["max_span_events"])

    events =
      Enum.map(keep, fn e ->
        {a, d} = attrs(g(e, :attributes), ctx)

        %{
          "time_ns" => uint(g(e, :time_unix_nano)),
          "name" => str(g(e, :name), @max_name_bytes),
          "attributes" => a,
          "dropped" => d + uint(g(e, :dropped_attributes_count))
        }
      end)

    {events, length(rest)}
  end

  defp links(list, ctx) do
    {keep, rest} = Enum.split(list(list), ctx.settings["max_span_links"])

    links =
      Enum.map(keep, fn l ->
        {a, d} = attrs(g(l, :attributes), ctx)

        %{
          "trace_id" => link_id(id(g(l, :trace_id), 16, ctx.format)),
          "span_id" => link_id(id(g(l, :span_id), 8, ctx.format)),
          "trace_state" => str(g(l, :trace_state), 1024),
          "attributes" => a,
          "dropped" => d + uint(g(l, :dropped_attributes_count))
        }
      end)

    {links, length(rest)}
  end

  defp link_id(:invalid), do: ""
  defp link_id(id), do: id

  ## logs

  defp log(l, res, sc, ctx) do
    time = uint(g(l, :time_unix_nano))
    observed = uint(g(l, :observed_time_unix_nano))

    ts_ns =
      cond do
        time > 0 -> time
        observed > 0 -> observed
        true -> ctx.now_ms * 1_000_000
      end

    {raw, dropped} = attrs(g(l, :attributes), ctx)
    {scrubbed, f1} = scrub(raw, ctx)
    raw_body = body(g(l, :body), ctx)
    {%{"body" => body}, f2} = scrub(%{"body" => raw_body}, ctx)
    ts = div(ts_ns, 1_000_000)

    with {:ok, who} <- subject(raw, res, ts, f1 ++ f2, ctx) do
      {:ok,
       {:otel_log,
        Map.merge(who, %{
          service_name: res.service,
          ts: ts,
          observed_ts: if(observed > 0, do: div(observed, 1_000_000), else: ts),
          time_ns: ts_ns,
          severity_number: Decode.enum(:severity, g(l, :severity_number)),
          severity_text: str(g(l, :severity_text), 64),
          body: body_text(body, ctx),
          event_name: str(g(l, :event_name), @max_key_bytes),
          trace_id: link_id(id(g(l, :trace_id), 16, ctx.format)),
          span_id: link_id(id(g(l, :span_id), 8, ctx.format)),
          flags: u32(g(l, :flags)),
          scope_name: sc.name,
          resource_attrs: res.json,
          attrs: json(scrubbed),
          dropped: u32(dropped + uint(g(l, :dropped_attributes_count))),
          retention_days: ctx.retention.otel
        })
        |> mark(ctx, res, f1 ++ f2 != [], %{body: body}, %{attrs: raw, body: raw_body})}}
    end
  end

  # a string body stays text; any other value is stored as its JSON
  defp body(v, ctx) do
    max = ctx.settings["max_log_body_bytes"]

    case any(v, 0, put_in(ctx.settings["max_attribute_value_bytes"], max)) do
      nil -> ""
      s when is_binary(s) -> s
      other -> other
    end
  end

  defp body_text(s, _ctx) when is_binary(s), do: s
  defp body_text(v, ctx), do: v |> Jason.encode!() |> cut(ctx.settings["max_log_body_bytes"])

  ## metrics

  defp metric_data(m) do
    case g(m, :data) do
      {kind, %{} = d} when is_map_key(@metric_kinds, kind) -> {kind, d}
      _ -> Enum.find_value(@metric_json, {:gauge, %{}}, &json_data(m, &1))
    end
  end

  defp json_data(m, {j, kind}) do
    case m do
      %{^j => %{} = d} -> {kind, d}
      _ -> nil
    end
  end

  defp point(kind, p, metric, res, sc, ctx) do
    time = uint(g(p, :time_unix_nano))
    {raw, _dropped} = attrs(g(p, :attributes), ctx)
    {scrubbed, findings} = scrub(raw, ctx)

    cond do
      metric.name == "" ->
        {:error, :invalid_metric}

      time == 0 ->
        {:error, :invalid_timestamp}

      res.drop? or PII.drop_event?(findings) ->
        {:error, :pii_dropped}

      true ->
        attrs = Map.new(scrubbed, fn {k, v} -> {k, if(is_binary(v), do: v, else: json(v))} end)

        key =
          :erlang.term_to_binary({metric.name, res.service, Enum.sort(attrs)}, [:deterministic])

        <<series::64, _::binary>> = :crypto.hash(:sha256, key)

        columns =
          @point_defaults
          |> Map.merge(metric)
          |> Map.merge(values(kind, p))
          |> Map.merge(%{
            series_hash: series,
            ts: div(time, 1_000_000),
            start_ts: div(uint(g(p, :start_time_unix_nano)), 1_000_000),
            service_name: res.service,
            attrs: attrs,
            resource_attrs: res.json,
            scope_name: sc.name,
            flags: u32(g(p, :flags)),
            retention_days: ctx.retention.otel_metrics
          })
          |> mark(
            ctx,
            res,
            findings != [],
            %{attrs: scrubbed, time_ns: time, start_ns: uint(g(p, :start_time_unix_nano))},
            %{attrs: raw}
          )

        {:ok, {:otel_metric, columns}}
    end
  end

  defp values(kind, p) when kind in [:gauge, :sum] do
    v =
      case p do
        %{value: {:as_double, f}} -> f
        %{value: {:as_int, i}} -> i
        %{"asDouble" => f} -> f
        %{"asInt" => i} -> int(i)
        %{"as_double" => f} -> f
        %{"as_int" => i} -> int(i)
        _ -> 0.0
      end

    %{value: double(v)}
  end

  defp values(:histogram, p),
    do:
      Map.merge(stats(p), %{
        bucket_bounds: Enum.map(list(g(p, :explicit_bounds)), &double/1),
        bucket_counts: Enum.map(list(g(p, :bucket_counts)), &uint/1)
      })

  defp values(:exponential_histogram, p) do
    pos = g(p, :positive)
    neg = g(p, :negative)

    Map.merge(stats(p), %{
      exp_scale: i32(g(p, :scale)),
      exp_zero_count: uint(g(p, :zero_count)),
      exp_offset: i32(g(pos, :offset)),
      bucket_counts: Enum.map(list(g(pos, :bucket_counts)), &uint/1),
      exp_negative_offset: i32(g(neg, :offset)),
      exp_negative_counts: Enum.map(list(g(neg, :bucket_counts)), &uint/1)
    })
  end

  defp values(:summary, p) do
    qs = list(g(p, :quantile_values))

    Map.merge(stats(p), %{
      quantiles: Enum.map(qs, &double(g(&1, :quantile))),
      quantile_values: Enum.map(qs, &double(g(&1, :value)))
    })
  end

  defp stats(p),
    do: %{
      count: uint(g(p, :count)),
      sum: double(g(p, :sum)),
      min: double(g(p, :min)),
      max: double(g(p, :max))
    }

  ## subject: identity, PII drop, DSR suppression

  defp subject(raw, res, ts_ms, findings, ctx) do
    app = find([raw, res.raw], @app_keys)
    anon = find([raw, res.raw], @anon_keys)

    cond do
      res.drop? or PII.drop_event?(findings) ->
        {:error, :pii_dropped}

      Suppression.drop?(ctx.env_id, ts_ms, anon, app) ->
        {:error, :dsr_suppressed}

      true ->
        {:ok,
         %{
           user_id: user(ctx.env_id, app, anon),
           distinct_id: app || anon || "",
           session_id: session(find([raw, res.raw], @session_keys)),
           identity_verified: ctx.verified
         }}
    end
  end

  defp find(maps, keys) do
    Enum.find_value(maps, fn m -> Enum.find_value(keys, &id_value(m[&1])) end)
  end

  defp id_value(s) when is_binary(s) and s != "" and byte_size(s) <= 200, do: s
  defp id_value(i) when is_integer(i), do: Integer.to_string(i)
  defp id_value(_), do: nil

  defp user(env_id, app, _anon) when is_binary(app), do: derive(env_id, :app_user, app)
  defp user(env_id, nil, anon) when is_binary(anon), do: derive(env_id, :anonymous, anon)
  defp user(_env_id, _app, _anon), do: @zero

  defp derive(env_id, kind, id) do
    {:ok, {_, bin}} = env_id |> Ket.ID.derive_user(kind, id) |> Ket.ID.decode()
    bin
  end

  defp session(s) when is_binary(s) do
    case Ecto.UUID.dump(s) do
      {:ok, bin} -> bin
      :error -> @zero
    end
  end

  defp session(_), do: @zero

  ## attributes and values

  defp attrs(kvs, ctx) do
    {keep, rest} = Enum.split(list(kvs), ctx.settings["max_attributes"])

    map =
      Enum.reduce(keep, %{}, fn kv, acc ->
        case str(g(kv, :key), @max_key_bytes) do
          "" -> acc
          k -> Map.put(acc, k, any(g(kv, :value), 0, ctx))
        end
      end)

    {map, length(rest)}
  end

  defp any(%{value: {k, x}}, d, ctx), do: any_value(k, x, d, ctx)

  defp any(%{} = m, d, ctx) do
    Enum.find_value(@any_json, fn {j, k} ->
      case m do
        %{^j => x} -> {:found, any_value(k, x, d, ctx)}
        _ -> nil
      end
    end)
    |> case do
      {:found, v} -> v
      nil -> nil
    end
  end

  defp any(_v, _d, _ctx), do: nil

  defp any_value(:string_value, s, _d, ctx), do: str(s, ctx.settings["max_attribute_value_bytes"])
  defp any_value(:bool_value, b, _d, _ctx) when is_boolean(b), do: b
  defp any_value(:int_value, i, _d, _ctx), do: int(i)
  defp any_value(:double_value, f, _d, _ctx), do: finite(f)
  defp any_value(_k, _x, d, _ctx) when d >= @max_depth, do: nil

  defp any_value(:array_value, a, d, ctx),
    do:
      a
      |> g(:values)
      |> list()
      |> Enum.take(ctx.settings["max_attributes"])
      |> Enum.map(&any(&1, d + 1, ctx))

  defp any_value(:kvlist_value, a, d, ctx) do
    a
    |> g(:values)
    |> list()
    |> Enum.take(ctx.settings["max_attributes"])
    |> Enum.reduce(%{}, fn kv, acc ->
      case str(g(kv, :key), @max_key_bytes) do
        "" -> acc
        k -> Map.put(acc, k, any(g(kv, :value), d + 1, ctx))
      end
    end)
  end

  # protobuf bytes are raw; OTLP/JSON already sends them base64
  defp any_value(:bytes_value, b, _d, %{format: :proto} = ctx) when is_binary(b),
    do: b |> Base.encode64() |> str(ctx.settings["max_attribute_value_bytes"])

  defp any_value(:bytes_value, b, _d, ctx),
    do: str(b, ctx.settings["max_attribute_value_bytes"])

  defp any_value(_k, _x, _d, _ctx), do: nil

  defp scrub(term, ctx), do: PII.scrub(term, :event_props, ctx.policy)

  defp json(v), do: Jason.encode!(v)

  ## scalars

  defp id(v, _n, _format) when v in [nil, ""], do: ""

  defp id(v, n, :proto) when is_binary(v) and byte_size(v) == n,
    do: nonzero(Base.encode16(v, case: :lower))

  defp id(v, n, :json) when is_binary(v) and byte_size(v) == 2 * n do
    case Base.decode16(v, case: :mixed) do
      {:ok, _} -> nonzero(String.downcase(v))
      :error -> :invalid
    end
  end

  defp id(_v, _n, _format), do: :invalid

  defp nonzero(hex), do: if(String.trim(hex, "0") == "", do: :invalid, else: hex)

  defp str(s, max) when is_binary(s) do
    s = if String.valid?(s), do: s, else: String.replace_invalid(s)
    if byte_size(s) <= max, do: s, else: cut(s, max)
  end

  defp str(_s, _max), do: ""

  # at a UTF-8 boundary
  defp cut(s, n) when byte_size(s) <= n, do: s

  defp cut(s, n) do
    case :unicode.characters_to_binary(binary_part(s, 0, n)) do
      {:incomplete, good, _} -> good
      good when is_binary(good) -> good
      _ -> ""
    end
  end

  defp int(i) when is_integer(i), do: i

  defp int(s) when is_binary(s) and byte_size(s) <= 24 do
    case Integer.parse(s) do
      {i, ""} -> i
      _ -> nil
    end
  end

  defp int(_), do: nil

  defp uint(v) do
    case int(v) do
      i when is_integer(i) and i > 0 -> min(i, 0xFFFFFFFFFFFFFFFF)
      _ -> 0
    end
  end

  defp u32(v), do: v |> uint() |> min(0xFFFFFFFF)

  defp i32(v) do
    case int(v) do
      i when is_integer(i) -> i |> max(-0x80000000) |> min(0x7FFFFFFF)
      _ -> 0
    end
  end

  defp finite(f) when is_float(f), do: f
  defp finite(i) when is_integer(i), do: i * 1.0

  defp finite(s) when is_binary(s) and byte_size(s) <= 64 do
    case Float.parse(s) do
      {f, ""} -> f
      _ -> nil
    end
  end

  defp finite(_), do: nil

  defp double(v), do: finite(v) || 0.0

  ## access

  @doc """
  The value of proto field `k` (its snake_case atom) of a decoded message: protobuf maps have atom keys, OTLP/JSON
  lowerCamelCase strings; snake_case strings (the proto's own names) are read as well.
  """
  @spec g(term(), atom()) :: term()
  def g(%{} = m, k) do
    camel = Map.get(@camel, k)

    case m do
      %{^k => v} -> v
      %{^camel => v} -> v
      _ -> Map.get(m, Map.get(@snake, k))
    end
  end

  def g(_m, _k), do: nil

  defp list(l) when is_list(l), do: l
  defp list(_), do: []
end
