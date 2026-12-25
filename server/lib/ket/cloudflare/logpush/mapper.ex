defmodule Ket.Cloudflare.Logpush.Mapper do
  @moduledoc """
  One Logpush record (a decoded NDJSON line) to what Ket stores (28 §11.1), without any lookup: `record/3` answers
  `%{logs, edge, change}`:

    * `logs`: log records in the shape of `request/1`, which makes the OTLP/JSON request `Ket.Otel.Normalize` takes
      (so the env's limits, PII policy and retention apply). `workers_trace_events` gives one per `Logs[]` entry, one per
      exception and one for the invocation; every other dataset but `http_requests` one, with its fields as
      `cloudflare.<Field>` attributes;
    * `edge`: an `edge_http_logs` row of an `http_requests` record, or of a `firewall_events` record whose rule ended
      the request; `ids` are the edge request ids a kept trace may have (the ray id, with and without the data
      center), `keep?` whether it is worth storing without one;
    * `change`: the chart annotation of an audit log record that changed something (`group` says what, `script` which
      worker);
    * `events` (only `zaraz_events`): the product events of a `client_request` record that name an event and a client.

  An `ai_gateway_events` log has the GenAI attributes (`gen_ai.*`) besides Cloudflare's own; the dataset's bodies are
  never asked for, and left out if they come.

  IP address fields follow the env's `ip_mode`, and URLs and paths lose their query string.
  """
  alias Ket.Cloudflare.Logpush.Datasets
  alias Ket.Compliance.PII
  alias Ket.Traces.Store

  @info 9
  @warn 13
  @error 17
  @levels %{"debug" => 5, "info" => @info, "log" => @info, "warn" => @warn, "error" => @error}
  # https://developers.cloudflare.com/workers/observability/traces/spans-and-attributes/ (cloudflare.outcome)
  @failed_outcomes ~w(exception exceededCpu exceededMemory)
  # `WorkerStatus` values that are not the worker's failure
  @fine_workers [
    "",
    "unknown",
    "ok",
    "success",
    "canceled",
    "clientDisconnected",
    "responseStreamDisconnected"
  ]
  @ray ~r/\A[0-9a-f]{16}\z/
  @path_max 2048
  @detail_max 1024
  @ip_field ~r/(?:IPs?|Address|Addr|Subnet)\z|\Aip(?:_address)?\z/
  @url_field ~r/(?:URL|URI|Path|Referr?er)\z|\A(?:url|uri|path)\z/

  # what a job must send for a row to have an id, a time and a place
  @required %{
    "workers_trace_events" => ~w(EventTimestampMs ScriptName),
    "http_requests" => ~w(RayID EdgeStartTimestamp EdgeResponseStatus)
  }
  # the names a client id goes by in the track properties, the user's own id first
  @zaraz_ids ~w(user_id client_id clientId distinct_id)
  @edge_fields ~w(RayID ParentRayID ZoneName EdgeStartTimestamp EdgeEndTimestamp EdgeTimeToFirstByteMs EdgeColoCode
    EdgeResponseStatus EdgeResponseBytes ClientRequestMethod ClientRequestHost ClientRequestPath
    ClientRequestProtocol ClientSSLProtocol ClientRequestUserAgent ClientRequestBytes ClientIP OriginIP OriginResponseStatus
    OriginResponseDurationMs CacheCacheStatus SecurityAction SecurityRuleID SecurityRuleDescription
    WorkerScriptName WorkerStatus WorkerSubrequest WorkerCPUTime WorkerWallTimeUs)

  @groups ~w(workers waf dns cache page_rules logpush)
  # in order: a rule about Logpush or a purge wins over the product it belongs to
  @group_patterns [
    {"logpush", ~r/logpush/, "Logpush job"},
    {"page_rules", ~r/page_?rule/, "page rule"},
    {"cache", ~r/purge/, "cache"},
    {"dns", ~r/dns_?record|\bdns\b/, "DNS record"},
    {"workers", ~r/\bworkers?\b|workers?[_ \/.]script|\/scripts\//, "worker"},
    {"waf", ~r/firewall|\bwaf\b|ruleset|rate_?limit|access_?rule/, "WAF rule"}
  ]
  @reads ~r/\A(?:view|read|get|list|login|logout|export|download)/i

  @type mapped :: %{logs: [map()], edge: map() | nil, change: map() | nil}

  @doc "The audit log groups that can become chart annotations."
  @spec groups() :: [String.t()]
  def groups, do: @groups

  @doc "The groups a new job annotates."
  @spec default_groups() :: [String.t()]
  def default_groups, do: ~w(workers waf dns cache)

  @doc "The fields a job of `dataset` must send."
  @spec required(String.t()) :: [String.t()]
  def required(dataset), do: @required[dataset] || [Datasets.get(dataset).time]

  @doc "The fields a new job of `dataset` asks for: those the mapper reads."
  @spec job_fields(String.t()) :: [String.t()]
  def job_fields("http_requests"), do: @edge_fields
  def job_fields(dataset), do: Datasets.get(dataset).fields

  @doc "Maps `record` of `dataset` (`privacy`: the env's); `{:error, reason}` when it has no usable time or ray id."
  @spec record(Datasets.t(), map(), map()) :: {:ok, mapped()} | {:error, atom()}
  def record(%{map: map} = dataset, record, privacy) do
    case time_ns(record[dataset.time]) do
      nil -> {:error, :no_time}
      ns -> map(map, dataset, record, ns, privacy)
    end
  end

  defp map("workers", _dataset, r, ns, _privacy),
    do: {:ok, %{logs: worker(r, ns), edge: nil, change: nil}}

  defp map("edge", _dataset, r, ns, _privacy) do
    with %{} = edge <- edge(r, ns), do: {:ok, %{logs: [], edge: edge, change: nil}}
  end

  defp map("firewall", dataset, r, ns, privacy) do
    ended? = ended?(r["Action"])
    log = generic(dataset, r, ns, privacy, if(ended?, do: @warn, else: @info))
    edge = if ended?, do: with({:error, _} <- firewall_edge(r, ns), do: nil)
    {:ok, %{logs: [log], edge: edge, change: nil}}
  end

  defp map("audit", dataset, r, ns, privacy) do
    # the request's own fields are named; whatever else Cloudflare puts into Raw stays out
    r = Map.replace_lazy(r, "Raw", &raw/1)

    {:ok,
     %{
       logs: [generic(dataset, r, ns, privacy, @info)],
       edge: nil,
       change: change(r, div(ns, 1_000_000))
     }}
  end

  defp map("ai_gateway", dataset, r, ns, privacy) do
    status = int(r["StatusCode"])
    severity = if status >= 400, do: @error, else: @info
    severity = if r["RateLimited"] == true, do: @warn, else: severity
    log = generic(dataset, r, ns, privacy, severity)
    {:ok, %{logs: [%{log | attrs: gen_ai(r) ++ log.attrs}], edge: nil, change: nil}}
  end

  defp map("zaraz", _dataset, r, ns, _privacy),
    do: {:ok, %{logs: [], edge: nil, change: nil, events: zaraz(r, ns)}}

  defp map("generic", dataset, r, ns, privacy) do
    severity = if dataset.severity == "warn", do: @warn, else: @info
    {:ok, %{logs: [generic(dataset, r, ns, privacy, severity)], edge: nil, change: nil}}
  end

  defp raw(%{} = raw), do: Map.take(raw, ~w(cf_ray_id method status_code uri))
  defp raw(_), do: nil

  # --- any dataset as a log -----------------------------------------------------------------------------------------

  defp generic(dataset, r, ns, privacy, severity) do
    values =
      for f <- dataset.fields,
          v <- [clean(f, r[f], privacy)],
          v not in [nil, "", [], %{}],
          into: %{},
          do: {f, v}

    summary =
      dataset.summary
      |> Enum.map(&text(values[&1]))
      |> Enum.reject(&(&1 == ""))
      |> Enum.join(" ")

    ray = values["RayID"]

    %{
      service: dataset.service,
      ns: ns,
      severity: severity,
      body: if(summary == "", do: dataset.name, else: summary),
      event: "cloudflare." <> dataset.name,
      attrs:
        [{"cloudflare.dataset", dataset.name}] ++
          if(is_binary(ray), do: [{"cloudflare.ray_id", ray}], else: []) ++
          for({k, v} <- Enum.sort(values), do: {"cloudflare." <> k, v})
    }
  end

  # https://opentelemetry.io/docs/specs/semconv/registry/attributes/gen-ai/
  defp gen_ai(r) do
    metrics = object(r["Metrics"])
    cost = metrics["cost"]

    attrs([
      {"gen_ai.provider.name", present(r["Provider"])},
      {"gen_ai.request.model", present(r["RequestedModel"]) || present(r["Model"])},
      {"gen_ai.response.model", present(r["Model"])},
      {"gen_ai.usage.input_tokens",
       tokens(metrics, ~r/\A(?:tokens?in|(?:input|prompt)tokens?)\z/)},
      {"gen_ai.usage.output_tokens",
       tokens(metrics, ~r/\A(?:tokens?out|(?:output|completion)tokens?)\z/)},
      {"http.response.status_code", positive(int(r["StatusCode"]))},
      {"ket.ai.cost_micros", if(is_number(cost), do: round(cost * 1_000_000))}
    ])
  end

  # Cloudflare documents `cost` and `durationMs` of Metrics; its token counts are found by any usual spelling
  defp tokens(metrics, re) do
    Enum.find_value(metrics, fn {k, v} ->
      if is_integer(v) and k |> String.downcase() |> String.replace("_", "") =~ re, do: v
    end)
  end

  defp clean(_name, %{} = m, p), do: Map.new(m, fn {k, v} -> {k, clean(k, v, p)} end)
  defp clean(name, l, p) when is_list(l), do: Enum.map(l, &clean(name, &1, p))

  defp clean(name, s, p) when is_binary(s) do
    cond do
      name =~ @ip_field -> ip(s, p)
      name =~ @url_field or String.starts_with?(s, ["http://", "https://"]) -> no_query(s)
      true -> s
    end
  end

  defp clean(_name, v, _p), do: v

  defp ip(s, privacy), do: %{"request.ip" => s} |> Store.privacy(privacy) |> elem(0)
  defp no_query(s), do: s |> String.split(["?", "#"], parts: 2) |> hd()

  # --- workers_trace_events -----------------------------------------------------------------------------------------

  defp worker(r, ns) do
    script = present(r["ScriptName"]) || "cloudflare-worker"
    outcome = text(r["Outcome"])
    type = text(r["EventType"])
    event = object(r["Event"])
    request = object(event["Request"])

    shared =
      attrs([
        {"cloudflare.dataset", "workers_trace_events"},
        {"cloudflare.script_name", script},
        {"cloudflare.script_version.id", object(r["ScriptVersion"])["ID"]},
        {"cloudflare.event_type", type},
        {"cloudflare.outcome", outcome},
        {"cloudflare.ray_id", event["RayID"]},
        {"cloudflare.dispatch_namespace", r["DispatchNamespace"]},
        {"cloudflare.entrypoint", r["Entrypoint"]},
        {"http.request.method", request["Method"]},
        {"url.full", no_query(text(request["URL"]))},
        # what names the run on every path when it has no ray id
        {"cloudflare.event_time", if(present(event["RayID"]) == nil, do: r["EventTimestampMs"])},
        {"cloudflare.scheduled_time",
         if(event["Cron"], do: event["ScheduledTimeMs"] || r["EventTimestampMs"])},
        {"faas.cron", event["Cron"]}
      ])

    invocation = %{
      service: script,
      ns: ns,
      severity: if(outcome in @failed_outcomes, do: @error, else: @info),
      body: [script, type, outcome] |> Enum.reject(&(&1 == "")) |> Enum.join(" "),
      event: "cloudflare.invocation",
      attrs:
        shared ++
          attrs([
            {"cloudflare.cpu_time_ms", r["CPUTimeMs"]},
            {"cloudflare.wall_time_ms", r["WallTimeMs"]},
            {"cloudflare.script_tags", r["ScriptTags"]},
            {"http.response.status_code", object(event["Response"])["Status"]},
            {"messaging.destination.name", event["Queue"]},
            {"messaging.batch.message_count", event["BatchSize"]}
          ])
    }

    row = %{service: script, attrs: shared}
    console(r["Logs"], row, ns) ++ exceptions(r["Exceptions"], row, ns) ++ [invocation]
  end

  defp console(logs, row, ns) do
    for %{} = l <- List.wrap(logs),
        do:
          Map.merge(row, %{
            ns: time_ns(l["TimestampMs"]) || ns,
            severity: @levels[text(l["Level"])] || @info,
            body: message(l["Message"]),
            event: ""
          })
  end

  defp exceptions(exceptions, row, ns) do
    for %{} = e <- List.wrap(exceptions) do
      name = present(e["Name"]) || "Error"
      text = message(e["Message"])

      Map.merge(row, %{
        ns: time_ns(e["TimestampMs"]) || ns,
        severity: @error,
        body: if(text == "", do: name, else: "#{name}: #{text}"),
        event: "exception",
        attrs:
          row.attrs ++
            attrs([
              {"exception.type", name},
              {"exception.message", text},
              {"exception.stacktrace", e["Stack"]}
            ])
      })
    end
  end

  # console.log("a", {b: 1}): the arguments with spaces between, as a terminal shows them
  defp message(l) when is_list(l), do: Enum.map_join(l, " ", &message/1)
  defp message(s) when is_binary(s), do: s
  defp message(nil), do: ""
  defp message(v), do: Jason.encode!(v)

  defp attrs(pairs), do: Enum.reject(pairs, fn {_, v} -> v in [nil, "", [], %{}] end)

  # --- zaraz_events as product events --------------------------------------------------------------------------------

  # https://developers.cloudflare.com/zaraz/http-events-api/ : what `zaraz.track(name, properties)` sent. A record of
  # another type is Zaraz' own log of the same request. An event without a client id has no user to belong to.
  defp zaraz(%{"EventType" => "client_request"} = r, ns) do
    for {%{} = e, i} <- r["Body"] |> zaraz_events() |> Enum.with_index(),
        client = object(e["client"]),
        name = present(client["__zarazTrack"]),
        {:ok, who} <- [zaraz_client(client)] do
      props =
        client
        |> Map.reject(fn {k, _} -> String.starts_with?(k, "__") or k in @zaraz_ids end)
        |> Map.merge(zaraz_page(object(e["system"])))

      Map.merge(who, %{
        "event" => if(name == "Pageview", do: "$pageview", else: name),
        "ts" => div(ns, 1_000_000),
        "properties" => props,
        # the same record delivered twice is the same event
        "id" => "#{ns}:#{i}:#{name}:#{Enum.join(Map.values(who), ":")}"
      })
    end
  end

  defp zaraz(_r, _ns), do: []

  defp zaraz_events(%{"events" => events}) when is_list(events), do: events

  defp zaraz_events(s) when is_binary(s) do
    case Jason.decode(s) do
      {:ok, %{} = body} -> zaraz_events(body)
      _ -> []
    end
  end

  defp zaraz_events(_), do: []

  defp zaraz_client(client) do
    user = present(client["user_id"])
    anonymous = Enum.find_value(@zaraz_ids -- ["user_id"], &present(client[&1]))

    case attrs([{"app_user_id", user}, {"anonymous_id", anonymous}]) do
      [] -> :error
      who -> {:ok, Map.new(who)}
    end
  end

  # never its cookies or addresses
  defp zaraz_page(system) do
    page = object(system["page"])
    device = object(system["device"])

    Map.new(
      attrs([
        {"$current_url", page["url"] |> text() |> no_query()},
        {"$referrer", page["referrer"] |> text() |> no_query()},
        {"$title", text(page["title"])},
        {"$locale", text(device["language"])}
      ])
    )
  end

  # --- http_requests and blocked requests as edge rows --------------------------------------------------------------

  defp edge(r, ns) do
    status = status(r["EdgeResponseStatus"])
    origin = int(r["OriginResponseStatus"])
    action = text(r["SecurityAction"])
    worker = text(r["WorkerStatus"])
    stop = time_ns(r["EdgeEndTimestamp"]) || ns

    row(r, ns, %{
      status: status,
      total_ms: max(stop - ns, 0) / 1_000_000,
      upstream_ms: float(r["OriginResponseDurationMs"]),
      upstream_address: cap(r["OriginIP"], 255),
      upstream_errors: origin_error(status, origin),
      rx_bytes: int(r["ClientRequestBytes"]),
      tx_bytes: int(r["EdgeResponseBytes"]),
      cache_status: cap(known(r["CacheCacheStatus"]), 32),
      security_action: cap(known(action), 64),
      worker_script: cap(r["WorkerScriptName"], 255),
      keep?: status >= 500 or ended?(action) or worker not in @fine_workers,
      details: [
        {"zone", r["ZoneName"]},
        {"parent_ray_id", if(text(r["ParentRayID"]) =~ @ray, do: r["ParentRayID"])},
        {"origin_status", positive(origin)},
        {"ttfb_ms", r["EdgeTimeToFirstByteMs"]},
        {"tls_protocol", if(r["ClientSSLProtocol"] != "none", do: r["ClientSSLProtocol"])},
        {"worker_status", known(worker)},
        {"worker_subrequest", if(r["WorkerSubrequest"] == true, do: true)},
        {"worker_cpu_us", positive(r["WorkerCPUTime"])},
        {"worker_wall_us", positive(r["WorkerWallTimeUs"])},
        {"security_rule_id", r["SecurityRuleID"]},
        {"security_rule", r["SecurityRuleDescription"]}
      ]
    })
  end

  defp firewall_edge(r, ns) do
    edge =
      row(r, ns, %{
        status: status(r["EdgeResponseStatus"]),
        security_action: cap(r["Action"], 64),
        keep?: true,
        details: [
          {"zone", r["ZoneName"]},
          {"security_source", r["Source"]},
          {"security_rule_id", r["RuleID"]},
          {"security_rule", r["Description"]}
        ]
      })

    # an http_requests job writes the fuller row of the same request
    with %{} <- edge, do: Map.put(edge, :if_absent?, true)
  end

  defp row(r, ns, facts) do
    ray = text(r["RayID"])
    colo = cap(r["EdgeColoCode"], 16)
    {%{keep?: keep?, details: details}, columns} = Map.split(facts, [:keep?, :details])

    if ray =~ @ray do
      %{
        ids: [ray | if(colo == "", do: [], else: ["#{ray}-#{colo}"])],
        keep?: keep?,
        if_absent?: false,
        columns:
          Map.merge(
            %{
              edge_request_id: ray,
              ts: div(ns, 1_000_000),
              edge_kind: "cloudflare",
              service_id: "",
              deployment_id: "",
              replica_id: "",
              method: cap(r["ClientRequestMethod"], 16),
              path: r["ClientRequestPath"] |> text() |> no_query() |> cap(@path_max),
              host: cap(r["ClientRequestHost"], 255),
              total_ms: 0.0,
              upstream_ms: 0.0,
              edge_region: colo,
              upstream_address: "",
              upstream_proto: "",
              downstream_proto: cap(r["ClientRequestProtocol"], 32),
              upstream_errors: "",
              response_details: details(details),
              # the client's address as sent; the writer applies the ip_mode of the env the row lands in
              ip: text(r["ClientIP"]),
              user_agent: cap(r["ClientRequestUserAgent"], @detail_max),
              rx_bytes: 0,
              tx_bytes: 0,
              cache_status: "",
              security_action: "",
              worker_script: ""
            },
            columns
          )
      }
    else
      {:error, :no_ray_id}
    end
  end

  # what #583 and #584 show and no column holds, as JSON
  defp details(pairs) do
    case attrs(pairs) do
      [] ->
        ""

      pairs ->
        Jason.encode!(
          Map.new(pairs, fn {k, v} -> {k, if(is_binary(v), do: cap(v, 120), else: v)} end)
        )
    end
  end

  defp origin_error(_status, origin) when origin >= 500, do: "the origin answered #{origin}"
  # 520-530: Cloudflare got no usable answer from the origin
  defp origin_error(status, 0) when status in 520..530,
    do: "no answer from the origin (#{status})"

  defp origin_error(_status, _origin), do: ""

  # an action that ended the request; a solved or skipped challenge did not
  defp ended?(action) do
    a = action |> text() |> String.downcase()

    String.starts_with?(
      a,
      ~w(block challenge jschallenge managedchallenge managed_challenge js_challenge) ++
        ["connectionclose"]
    ) and
      not String.ends_with?(a, ~w(solved bypassed skipped))
  end

  # --- audit logs as annotations ------------------------------------------------------------------------------------

  # audit_logs_v2 and the older audit_logs name the same facts differently
  defp change(r, ms) do
    action = text(r["ActionType"])
    uri = text(object(r["Raw"])["uri"])
    id = text(r["AuditLogID"] || r["ID"])

    what =
      [r["ResourceProduct"], r["ResourceType"], action, no_query(uri)]
      |> Enum.map_join(" ", &text/1)
      |> String.downcase()

    with true <- id != "" and action != "" and not (action =~ @reads) and done?(r["ActionResult"]),
         {group, _, label} <- Enum.find(@group_patterns, fn {_, re, _} -> what =~ re end) do
      %{
        group: group,
        script: if(group == "workers", do: script(r, uri)),
        kind: if(group == "workers", do: "deploy", else: "infra"),
        source_ref: "cloudflare:" <> String.slice(id, 0, 128),
        ms: ms,
        text: "Cloudflare: #{verb(action)} #{label}#{subject(group, r, uri)}#{by(r)}",
        tags: ["cloudflare", group]
      }
    else
      _ -> nil
    end
  end

  # "success" (v2), true (v1), or not said
  defp done?(result) when is_binary(result),
    do: String.downcase(result) =~ ~r/\A(success|succeeded|ok|true)?\z/

  defp done?(result), do: result != false

  defp verb(action), do: action |> String.downcase() |> String.replace("_", " ") |> cap(64)

  defp subject("workers", r, uri) do
    if name = script(r, uri), do: " " <> cap(name, 128), else: ""
  end

  defp subject(_group, r, _uri) do
    if zone = present(r["ZoneName"]), do: " in #{cap(zone, 255)}", else: ""
  end

  defp script(r, uri) do
    case Regex.run(~r/\/scripts\/([^\/?]+)/, uri) do
      [_, name] -> decoded(name)
      nil -> present(r["ResourceID"])
    end
  end

  defp by(r) do
    if email = present(r["ActorEmail"]), do: " by " <> cap(PII.mask(email), 128), else: ""
  end

  # the sender's bytes: `%zz` is not an escape, and `%FF` or `%00` is no text a database stores
  defp decoded(name) do
    decoded = URI.decode(name)
    if String.printable?(decoded), do: decoded, else: name
  rescue
    ArgumentError -> name
  end

  # --- values -------------------------------------------------------------------------------------------------------

  @doc """
  A Logpush time in unix nanoseconds, in any `timestamp_format`: RFC 3339, or a number in seconds, milliseconds,
  microseconds or nanoseconds (told apart by size). nil when it is none of these.
  """
  @spec time_ns(term()) :: integer() | nil
  def time_ns(n) when is_integer(n) and n > 0 do
    cond do
      n < 100_000_000_000 -> n * 1_000_000_000
      n < 100_000_000_000_000 -> n * 1_000_000
      n < 100_000_000_000_000_000 -> n * 1_000
      n < 0x7FFFFFFFFFFFFFFF -> n
      true -> nil
    end
  end

  def time_ns(f) when is_float(f) and f > 0 and f < 1.0e18, do: time_ns(trunc(f))

  def time_ns(s) when is_binary(s) do
    case Integer.parse(s) do
      {n, ""} ->
        time_ns(n)

      _ ->
        case DateTime.from_iso8601(s) do
          {:ok, dt, _} -> positive(DateTime.to_unix(dt, :nanosecond))
          _ -> nil
        end
    end
  end

  def time_ns(_), do: nil

  @doc "The OTLP/JSON logs request of `logs`, one resource per service in order of appearance."
  @spec request([map()]) :: map()
  def request(logs) do
    by_service = Enum.group_by(logs, & &1.service)

    %{
      "resourceLogs" =>
        for service <- logs |> Enum.map(& &1.service) |> Enum.uniq() do
          %{
            "resource" => %{"attributes" => [attribute({"service.name", service})]},
            "scopeLogs" => [
              %{
                "scope" => %{"name" => "cloudflare.logpush"},
                "logRecords" => Enum.map(by_service[service], &log_record/1)
              }
            ]
          }
        end
    }
  end

  defp log_record(l) do
    %{
      "timeUnixNano" => l.ns,
      "severityNumber" => l.severity,
      "severityText" => severity_text(l.severity),
      "eventName" => l.event,
      "body" => %{"stringValue" => l.body},
      "attributes" => Enum.map(l.attrs, &attribute/1)
    }
  end

  defp severity_text(5), do: "DEBUG"
  defp severity_text(@info), do: "INFO"
  defp severity_text(@warn), do: "WARN"
  defp severity_text(@error), do: "ERROR"

  defp attribute({k, v}), do: %{"key" => k, "value" => any(v)}

  defp any(v) when is_binary(v), do: %{"stringValue" => v}
  defp any(v) when is_boolean(v), do: %{"boolValue" => v}
  defp any(v) when is_integer(v), do: %{"intValue" => v}
  defp any(v) when is_float(v), do: %{"doubleValue" => v}
  defp any(v) when is_list(v), do: %{"arrayValue" => %{"values" => Enum.map(v, &any/1)}}
  defp any(%{} = v), do: %{"kvlistValue" => %{"values" => Enum.map(v, &attribute/1)}}
  defp any(nil), do: %{}

  defp object(%{} = m), do: m
  defp object(_), do: %{}

  defp text(s) when is_binary(s), do: s
  defp text(v) when is_number(v) or is_boolean(v), do: to_string(v)

  defp text(l) when is_list(l),
    do: l |> Enum.map(&text/1) |> Enum.reject(&(&1 == "")) |> Enum.join(", ")

  defp text(_), do: ""

  defp present(v) do
    case text(v) do
      "" -> nil
      s -> s
    end
  end

  # Cloudflare's word for "does not apply"
  defp known("unknown"), do: ""
  defp known(v), do: v

  defp positive(n) when is_number(n) and n > 0, do: n
  defp positive(_), do: nil

  defp int(n) when is_integer(n), do: max(n, 0)
  defp int(n) when is_float(n), do: n |> trunc() |> max(0)
  defp int(_), do: 0

  defp status(v), do: min(int(v), 65_535)

  defp float(n) when is_number(n) and n > 0, do: n / 1
  defp float(_), do: 0.0

  defp cap(s, max), do: s |> text() |> String.slice(0, max)
end
