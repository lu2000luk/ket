defmodule Ket.Integrations.Obs.Axiom do
  @moduledoc """
  Kind `axiom` (21 §3.3–§3.4, #399): traces and logs with APL (`POST /v1/query/_apl?format=tabular`, paged by `_time`)
  and metrics with MPL (`POST /v1/query/_mpl`), both on the edge deployment the datasets live in; metric, tag and value
  names from `/v1/query/metrics/info`. Export is OTLP protobuf to the same edge with an ingest token of its own, each
  signal to its dataset. (`/v1/datasets/_apl` on api.axiom.co ends on 2026-12-31 and is not used.)

  Axiom keeps an attribute OpenTelemetry's conventions know in the field `attributes.<name>` and any other in the map
  field `attributes.custom` (the same for `resource`), and refuses a query that names a field the dataset does not
  have, so a query with filters reads the dataset's schema first.
  """
  @behaviour Ket.Integrations.Kind
  @behaviour Ket.Integrations.Obs

  alias Ket.Integrations.Obs
  alias Ket.Integrations.Obs.{Common, Otlp, Saas}
  alias Ket.Obs.Query

  @all ~w(traces logs metrics)
  @vendor_page 1000
  @range %{"page_size" => 10_000, "max_range_s" => 86_400}
  @ids 100
  @names 1000
  @max_series 500
  @edges %{
    "us-east-1" => "https://us-east-1.aws.edge.axiom.co",
    "eu-central-1" => "https://eu-central-1.aws.edge.axiom.co"
  }
  @partial "Axiom answered only part of the query (status.isPartial): read fewer services (services, exclude_services) or a shorter time"
  @bodies ~w(body message msg)
  @levels ~w(severity_text severity level)
  @services ~w(service.name service)

  @matrix %{
    "push" => Obs.row(@all),
    "pull" => Obs.row(@all, @range),
    "federated" => Obs.row(@all, %{"page_size" => 10_000}),
    "backfill" => Obs.row(@all, @range),
    "export" => Obs.row(@all, %{"format" => "otlp"}),
    "verify" => [
      "MPL (metrics queries) is in public preview at Axiom",
      "How a tabular result writes the timespan field duration is not documented: nanoseconds, 1m2.5s and 00:01:02.5 are all read"
    ]
  }

  # columns that are fields of the span or the record, not attributes
  @span_columns ~w(_time _sysTime _rowID trace_id span_id parent_span_id name kind duration error status.code
    status.message service.name events links scope.name scope.version trace_state span_flags)
  @log_columns ~w(_time _sysTime _rowID trace_id span_id severity_number service.name service scope.name scope.version
    observed_timestamp flags) ++ @bodies ++ @levels

  @impl Ket.Integrations.Kind
  def meta,
    do: %{
      title: "Axiom",
      category: :observability,
      description:
        "Traces, logs and metrics pulled, backfilled and searched live from Axiom; Ket's data sent by OTLP.",
      docs: "docs/admin/integrations/saas-observability.md"
    }

  @impl Ket.Integrations.Kind
  def config_schema do
    names = %{"metric_names" => Saas.list_setting("Pulled metrics", "e.g. http.server.duration")}
    dataset = [pattern: "^[A-Za-z0-9_.-]+$", maxLength: 128]

    Saas.config_schema(
      __MODULE__,
      [],
      names
      |> Saas.metric_properties()
      |> Map.merge(Common.lookback_property())
      |> Map.merge(%{
        "edge" => Saas.choice("Edge deployment", Map.keys(@edges), "us-east-1"),
        "traces_dataset" =>
          Common.text_setting("Traces dataset", "Read and exported to", dataset),
        "logs_dataset" => Common.text_setting("Logs dataset", "Read and exported to", dataset),
        "metrics_dataset" =>
          Common.text_setting("Metrics dataset", "Of kind metrics; read and exported to", dataset),
        "api_token" =>
          Saas.secret_setting("API token", "For reading; Query permission on the datasets"),
        "ingest_token" =>
          Saas.secret_setting("Ingest token", "For sending Ket's data; Ingest permission")
      })
    )
  end

  @impl Ket.Integrations.Kind
  def capabilities, do: Obs.capabilities(@matrix)

  @impl Ket.Integrations.Kind
  def test(inst, _opts) do
    now = System.system_time(:millisecond)
    window = {now - 900_000, now}

    case Enum.find(@all, &inst.config["#{&1}_dataset"]) do
      nil ->
        {:error, "no dataset is set: name traces_dataset, logs_dataset or metrics_dataset"}

      "metrics" ->
        inst |> info("metrics", window) |> Saas.reachable(%{"dataset" => "metrics"})

      signal ->
        inst
        |> apl(signal, "limit 1", ns(window))
        |> Saas.reachable(%{"dataset" => inst.config["#{signal}_dataset"]})
    end
  end

  @impl Ket.Integrations.Kind
  def health(inst, opts), do: with({:ok, _} <- test(inst, opts), do: :ok)

  @impl Ket.Integrations.Kind
  def sync(inst, args, opts), do: Obs.sync(__MODULE__, inst, args, opts)

  @impl Ket.Integrations.Obs
  def matrix, do: @matrix

  @impl Ket.Integrations.Obs
  def push_guide(inst, _opts) do
    dataset = fn signal -> (inst && inst.config["#{signal}_dataset"]) || "<#{signal}-dataset>" end

    Common.otlp_guide(
      "axiom",
      (inst && inst.config["export_endpoint"]) || edge(inst),
      [
        {"authorization", "Bearer <AXIOM_API_TOKEN>"},
        {"x-axiom-dataset", dataset.("traces")},
        {"x-axiom-metrics-dataset", dataset.("metrics")}
      ],
      [
        "Axiom needs a dataset per signal: for logs add a second exporter with x-axiom-dataset: #{dataset.("logs")}.",
        "The metrics dataset must be of kind metrics."
      ]
    )
  end

  @impl Ket.Integrations.Obs
  def pull(inst, req, _opts), do: page(inst, :pull, req)

  @impl Ket.Integrations.Obs
  def backfill(inst, req, _opts), do: page(inst, :backfill, req)

  @impl Ket.Integrations.Obs
  def encode(inst, signal, req) do
    header = if signal == "metrics", do: "x-axiom-metrics-dataset", else: "x-axiom-dataset"

    with {:ok, token} <-
           Saas.secret(inst, "ingest_token", "Axiom, Settings, API tokens, Ingest permission"),
         {:ok, dataset} <- dataset(inst, signal) do
      headers = [{"authorization", "Bearer " <> token}, {header, dataset}]
      Saas.otlp_wire(inst, signal, req, edge(inst), headers)
    end
  end

  defp edge(%{config: %{"edge" => edge}}) when is_map_key(@edges, edge), do: @edges[edge]
  defp edge(_), do: @edges["us-east-1"]

  defp dataset(inst, signal) do
    case inst.config["#{signal}_dataset"] do
      d when is_binary(d) and d != "" -> {:ok, d}
      _ -> {:error, "#{signal}_dataset is not set: name it, or take #{signal} out of the signals"}
    end
  end

  # --- reads --------------------------------------------------------------------------------------------------------

  defp page(inst, mode, %{signal: "metrics"} = req) do
    Saas.metric_page(inst, mode, req, inst.config["metric_names"] || [], fn name, window ->
      with {:ok, series} <- mpl(inst, name, [], "avg", nil, window) do
        {:ok,
         for({labels, points} <- series, [t, v] <- points, v, do: Saas.point(name, labels, t, v))}
      end
    end)
  end

  defp page(inst, _mode, %{signal: signal, from_ms: from, to_ms: to, limit: limit}) do
    window = {from, to}

    with {:ok, conds} <- services(inst, signal, window),
         {:ok, items, more?} <- read(inst, signal, conds, window, limit, :asc),
         do: Common.page(inst, signal, items, more?)
  end

  defp read(inst, signal, conds, window, limit, :longest) do
    stages = Enum.map(conds, &("where " <> &1)) ++ ["sort by duration desc", "limit #{limit}"]

    with {:ok, rows, more?} <-
           inst |> apl(signal, Enum.join(stages, " | "), ns(window)) |> Common.one_page(limit),
         do: {:ok, items(signal, rows), more?}
  end

  defp read(inst, signal, conds, window, limit, dir) do
    stages = Enum.map_join(conds, &"where #{&1} | ") <> "sort by _time #{dir} | limit "
    read = fn window, n -> apl(inst, signal, stages <> to_string(n), window) end
    time = &(Common.iso_ns(&1["_time"]) || 0)

    with {:ok, rows, more?} <-
           Common.collect_by_time(limit, @vendor_page, ns(window), dir, time, read),
         do: {:ok, items(signal, rows), more?}
  end

  defp ns({from, to}), do: {from * 1_000_000, to * 1_000_000}

  # the rows of an APL query over `[from, to)` in ns; whether endTime counts is not documented, the filter is exact
  defp apl(inst, signal, stages, {from, to}) do
    {from, to} = {Common.ns_iso(from), Common.ns_iso(to)}

    with {:ok, dataset} <- dataset(inst, signal) do
      apl =
        "#{ident(dataset)} | where _time >= datetime(#{string(from)}) and _time < datetime(#{string(to)}) | " <>
          stages

      json = %{"apl" => apl, "startTime" => from, "endTime" => to}

      case request(inst, "POST", "v1/query/_apl", query: %{"format" => "tabular"}, json: json) do
        {:ok, %{"status" => %{"isPartial" => true}, "tables" => [table | _]}} ->
          {:cut, rows(table), @partial}

        {:ok, %{"status" => %{"isPartial" => true}}} ->
          {:cut, [], @partial}

        {:ok, %{"tables" => tables}} when is_list(tables) ->
          {:ok, rows(List.first(tables))}

        {:ok, _} ->
          {:error, "the reply is not an Axiom query result"}

        failure ->
          failure
      end
    end
  end

  # a table holds its values by column
  defp rows(%{"fields" => fields, "columns" => columns}) when is_list(columns) do
    names = Enum.map(fields, & &1["name"])
    Enum.zip_with(columns, &(names |> Enum.zip(&1) |> Map.new()))
  end

  defp rows(_), do: []

  defp request(inst, method, path, opts) do
    with {:ok, token} <-
           Saas.secret(inst, "api_token", "reads need one (Axiom, Settings, API tokens)") do
      inst
      |> Saas.at(edge(inst))
      |> Saas.as(%{"bearer_token" => token})
      |> Common.request(method, path, opts)
    end
  end

  # the dataset's field names in the window
  defp fields(inst, signal, window) do
    case apl(inst, signal, "getschema", ns(window)) do
      {:ok, rows} -> {:ok, MapSet.new(rows, & &1["ColumnName"])}
      # a filter on a field that is missing here would match nothing
      {:cut, _rows, m} -> {:partial, m}
      failure -> failure
    end
  end

  # --- APL ----------------------------------------------------------------------------------------------------------

  defp services(inst, signal, window) do
    {only, except} = Common.service_lists(inst)

    if only == [] and except == [] do
      {:ok, []}
    else
      with {:ok, fields} <- fields(inst, signal, window) do
        named = known(@services, fields)

        {:ok,
         if(only == [], do: [], else: [either(named, &one_of(&1, only))]) ++
           if(except == [], do: [], else: ["not(#{either(named, &one_of(&1, except))})"])}
      end
    end
  end

  # the fields among `names` the dataset has
  defp known(names, fields), do: names |> Enum.filter(&(&1 in fields)) |> Enum.map(&ident/1)

  # where the value of attribute `name` may be
  defp places(name, fields) do
    maps =
      for map <- ["attributes.custom", "resource.custom"],
          map in fields,
          do: "#{ident(map)}[#{string(name)}]"

    known([name, "attributes." <> name, "resource." <> name], fields) ++ maps
  end

  # a filter on a field the dataset does not have matches nothing
  defp either([], _cond), do: "1 == 0"
  defp either(places, cond), do: "(#{Enum.map_join(places, " or ", cond)})"

  defp one_of(place, values), do: "#{place} in (#{Enum.map_join(values, ", ", &string/1)})"

  defp attribute({k, v}, fields),
    do: either(places(k, fields), &"tostring(#{&1}) == #{string(v)}")

  defp ident(name), do: "['" <> String.replace(name, ["\\", "'"], &("\\" <> &1)) <> "']"
  defp string(s), do: Jason.encode!(s)

  # --- rows ---------------------------------------------------------------------------------------------------------

  defp items("traces", rows),
    do: rows |> Enum.map(&span/1) |> Enum.filter(&(&1["trace_id"] && &1["span_id"]))

  defp items("logs", rows), do: Enum.map(rows, &log/1)

  defp span(r) do
    start = Common.iso_ns(r["_time"]) || 0
    {resource, attributes} = attributes(r, @span_columns)

    %{
      "trace_id" => Otlp.hex(r["trace_id"]),
      "span_id" => Otlp.hex(r["span_id"]),
      "parent_span_id" => Otlp.hex(r["parent_span_id"]),
      "name" => r["name"],
      "kind" => Otlp.kind_number(r["kind"]),
      "status_code" => status(r),
      "status_message" => r["status.message"] || "",
      "service" => r["service.name"] || "unknown_service",
      "start_ns" => start,
      "end_ns" => start + duration_ns(r["duration"]),
      "attributes" => attributes,
      "resource" => resource,
      "events" => for(%{} = e <- List.wrap(r["events"]), do: event(e, start)),
      "links" => for(%{} = l <- List.wrap(r["links"]), l = link(l), do: l)
    }
  end

  defp status(%{"error" => true}), do: 2

  defp status(r) do
    case String.upcase(to_string(r["status.code"])) do
      "ERROR" -> 2
      "OK" -> 1
      _ -> 0
    end
  end

  defp event(e, start),
    do: %{
      "time_ns" => Common.iso_ns(e["timestamp"]) || Otlp.int(e["timestamp"]) || start,
      "name" => e["name"] || "",
      "attributes" => Common.flatten(e["attributes"] || %{})
    }

  defp link(l) do
    with t when is_binary(t) <- Otlp.hex(l["trace_id"]),
         s when is_binary(s) <- Otlp.hex(l["span_id"]),
         do: %{
           "trace_id" => t,
           "span_id" => s,
           "attributes" => Common.flatten(l["attributes"] || %{})
         }
  end

  defp log(r) do
    {resource, attributes} = attributes(r, @log_columns)
    text = @levels |> Enum.find_value("", &r[&1]) |> to_string()

    %{
      "time_ns" => Common.iso_ns(r["_time"]) || 0,
      "service" => Enum.find_value(@services, "unknown_service", &r[&1]),
      "severity_number" => Otlp.int(r["severity_number"]) || Common.severity_number(text),
      "severity_text" => text,
      "body" => @bodies |> Enum.find_value("", &r[&1]) |> Common.text(),
      "trace_id" => Otlp.hex(r["trace_id"]),
      "span_id" => Otlp.hex(r["span_id"]),
      "attributes" => attributes,
      "resource" => resource
    }
  end

  defp attributes(row, columns) do
    {resource, attributes} =
      row
      |> Map.drop(columns)
      |> Common.flatten()
      |> Enum.split_with(fn {k, _} -> String.starts_with?(k, "resource.") end)

    {strip(resource, "resource."), strip(attributes, "attributes.")}
  end

  defp strip(pairs, prefix),
    do:
      Map.new(pairs, fn {k, v} ->
        {k |> String.replace_prefix(prefix, "") |> String.replace_prefix("custom.", ""), v}
      end)

  @doc "Nanoseconds of a timespan: a number of them, Go's `1m2.5s` or `00:01:02.5000000`; 0 when it is none of these."
  def duration_ns(n) when is_number(n), do: round(n)

  def duration_ns(s) when is_binary(s) do
    case Regex.run(~r/\A(?:(\d+)\.)?(\d+):(\d\d):(\d\d(?:\.\d+)?)\z/, s) do
      [_, d, h, m, sec] ->
        days = if d == "", do: 0, else: String.to_integer(d)

        (days * 86_400 + String.to_integer(h) * 3600 + String.to_integer(m) * 60)
        |> Kernel.*(1_000_000_000)
        |> Kernel.+(part(sec, 1_000_000_000))

      nil ->
        ~r/(\d+(?:\.\d+)?)(ns|us|µs|ms|s|m|h)/u
        |> Regex.scan(s)
        |> Enum.map(fn [_, n, unit] -> part(n, unit_ns(unit)) end)
        |> Enum.sum()
    end
  end

  def duration_ns(_), do: 0

  defp part(number, unit) do
    {n, ""} = Float.parse(number)
    round(n * unit)
  end

  defp unit_ns("ns"), do: 1
  defp unit_ns(u) when u in ["us", "µs"], do: 1000
  defp unit_ns("ms"), do: 1_000_000
  defp unit_ns("s"), do: 1_000_000_000
  defp unit_ns("m"), do: 60_000_000_000
  defp unit_ns("h"), do: 3_600_000_000_000

  # --- metrics ------------------------------------------------------------------------------------------------------

  # [{tags, [[ts_ms, value]]}] of one metric at a step; `group` is `{by, function}` or nil for every series
  defp mpl(inst, name, matchers, align, group, {from, to, step}) do
    with {:ok, dataset} <- dataset(inst, "metrics") do
      filters = Enum.map(matchers, &"where #{filter(&1)}")

      stages =
        filters ++
          ["align to #{div(step, 1000)}s using #{align}"] ++
          case group do
            nil -> []
            {[], function} -> ["group using #{function}"]
            {by, function} -> ["group by #{Enum.map_join(by, ", ", &tag/1)} using #{function}"]
          end

      json = %{
        "mpl" => Enum.join(["#{tag(dataset)}:#{tag(name)}" | stages], " | "),
        "startTime" => Common.iso(from),
        "endTime" => Common.iso(to)
      }

      case request(inst, "POST", "v1/query/_mpl", query: %{"format" => "metrics-v2"}, json: json) do
        {:ok, %{"series" => series}} when is_list(series) ->
          {:ok, Enum.map(series, &series(&1, {from, to}))}

        {:ok, _} ->
          {:error, "the reply is not an Axiom metrics result"}

        failure ->
          failure
      end
    end
  end

  # evenly spaced values from `start`
  defp series(s, {from, to}) do
    labels = Map.new(s["tags"] || %{}, fn {k, v} -> {k, Common.text(v)} end)

    points =
      for {v, i} <- Enum.with_index(List.wrap(s["data"])),
          t = s["start"] + i * s["resolution"],
          t >= from and t < to,
          do: [t, v]

    {labels, points}
  end

  defp tag(name), do: "`" <> String.replace(name, ["`", "\\"], "") <> "`"

  # tags keep their type, and "200" is no 200: a value that reads as a number or a boolean is asked for as both
  defp filter({k, op, v}) when op in ["=", "!="] do
    typed = if v =~ ~r/\A(-?\d+(\.\d+)?|true|false)\z/, do: [string(v), v], else: [string(v)]
    any = Enum.map_join(typed, " or ", &"#{tag(k)} == #{&1}")
    if op == "=", do: "(#{any})", else: "not (#{any})"
  end

  # PromQL matchers are anchored; / ends the literal
  defp filter({k, op, v}) do
    op = if op == "=~", do: "==", else: "!="
    "#{tag(k)} #{op} #/^(?:#{String.replace(v, "/", "\\/")})$/"
  end

  # the names under /v1/query/metrics/info/datasets/{dataset}/
  defp info(inst, path, {from, to}) do
    with {:ok, dataset} <- dataset(inst, "metrics") do
      path = "v1/query/metrics/info/datasets/#{dataset}/#{path}"

      case request(inst, "GET", path,
             query: %{"start" => Common.iso(from), "end" => Common.iso(to)}
           ) do
        {:ok, list} when is_list(list) ->
          {:ok, list |> Enum.take(@names) |> Enum.map(&Common.text/1)}

        {:ok, _} ->
          {:ok, []}

        failure ->
          failure
      end
    end
  end

  # --- normalized queries -------------------------------------------------------------------------------------------

  @impl Ket.Integrations.Kind
  def query(inst, %Query.TraceGet{trace_id: id} = q, _opts) do
    conds = ["trace_id == #{string(id)}"]

    case read(inst, "traces", conds, Common.trace_window(inst, q), 10_000, :asc) do
      {:ok, spans, more?} -> Common.trace_result(spans, more?)
      failure -> Common.query_failed(failure)
    end
  end

  def query(inst, %Query.TraceSearch{} = q, _opts) do
    window = {q.from_ms, q.to_ms}

    fields = if q.attributes == [], do: {:ok, MapSet.new()}, else: fields(inst, "traces", window)

    case fields do
      {:ok, fields} -> search(inst, q, window, fields)
      failure -> Common.query_failed(failure)
    end
  end

  def query(inst, %Query.LogSearch{} = q, _opts) do
    window = {q.from_ms, q.to_ms}

    with {:ok, fields} <- fields(inst, "logs", window) do
      bodies = known(@bodies, fields)

      conds =
        [
          q.services != [] && either(known(@services, fields), &one_of(&1, q.services)),
          severity(q, fields),
          q.contains && either(bodies, &"#{&1} contains_cs #{string(q.contains)}"),
          q.regex && either(bodies, &"#{&1} matches regex #{string(q.regex)}"),
          q.trace_id && either(known(["trace_id"], fields), &"#{&1} == #{string(q.trace_id)}")
        ]
        |> Enum.filter(&is_binary/1)
        |> Kernel.++(Enum.map(q.attributes, &attribute(&1, fields)))

      dir = if q.direction == "forward", do: :asc, else: :desc
      read(inst, "logs", conds, window, q.limit, dir)
    end
    |> Common.log_result(q)
  end

  def query(inst, %Query.MetricRange{} = q, _opts) do
    {align, group} =
      case q.aggregation do
        nil -> {"avg", nil}
        "count" -> {"count", {q.by, "sum"}}
        agg -> {agg, {q.by, agg}}
      end

    window = {q.from_ms, q.to_ms, q.step_s * 1000}

    case mpl(inst, q.name, q.matchers, align, group, window) do
      {:ok, series} ->
        series |> Enum.take(@max_series) |> Saas.series(length(series) > @max_series)

      failure ->
        Common.query_failed(failure)
    end
  end

  def query(inst, %Query.Labels{signal: "metrics", name: name} = q, _opts) do
    window = {q.from_ms, q.to_ms}

    case name do
      nil ->
        with(
          {:ok, tags} <- info(inst, "tags", window),
          do: {:ok, %{"names" => ["__name__" | tags]}}
        )

      "__name__" ->
        values(info(inst, "metrics", window))

      tag ->
        values(info(inst, "tags/#{URI.encode(tag, &URI.char_unreserved?/1)}/values", window))
    end
    |> answer()
  end

  def query(inst, %Query.Labels{signal: signal, name: nil} = q, _opts) do
    with {:ok, fields} <- fields(inst, signal, {q.from_ms, q.to_ms}) do
      names =
        for f <- fields,
            not String.starts_with?(f, "_"),
            do: String.replace_prefix(f, "attributes.", "")

      {:ok, %{"names" => names |> Enum.sort() |> Enum.take(@names)}}
    end
    |> answer()
  end

  def query(inst, %Query.Labels{signal: signal, name: name} = q, _opts) do
    window = {q.from_ms, q.to_ms}

    with {:ok, fields} <- fields(inst, signal, window),
         [place | _] <- places(name, fields),
         stages =
           "summarize n = count() by v = tostring(#{place}) | sort by n desc | limit #{@names}",
         {:ok, rows, cut?} <- inst |> apl(signal, stages, ns(window)) |> Common.rows() do
      values = for %{"v" => v} when v not in [nil, ""] <- rows, do: v
      {:ok, %{"values" => values, "partial" => cut?}}
    else
      [] -> {:ok, %{"values" => []}}
      failure -> answer(failure)
    end
  end

  def query(_inst, _q, _opts),
    do: {:error, "axiom answers normalized queries (Ket.Obs.Query)"}

  defp search(inst, q, window, fields) do
    conds =
      [
        q.service && "['service.name'] == " <> string(q.service),
        q.span_name && "name == " <> string(q.span_name),
        q.status && status_is(q.status)
      ]
      |> Enum.reject(&is_nil/1)
      |> Kernel.++(Enum.map(q.attributes, &attribute(&1, fields)))

    Common.search_traces(
      q,
      fn n, order ->
        read(inst, "traces", conds, window, n, if(order == :longest, do: :longest, else: :desc))
      end,
      fn ids, from, to, n ->
        Common.whole(ids, @ids, n, fn ids, n ->
          read(inst, "traces", [one_of("trace_id", ids)], {from, to}, n, :asc)
        end)
      end
    )
  end

  defp values({:ok, list}), do: {:ok, %{"values" => list}}
  defp values(failure), do: failure

  defp answer({:ok, result}), do: {:ok, result}
  defp answer(failure), do: Common.query_failed(failure)

  # `error` is set on every span, `status.code` only on those with a status
  defp status_is("error"), do: "error == true"
  defp status_is("ok"), do: ~s{tolower(['status.code']) == "ok"}

  defp status_is(_unset),
    do: ~s{(error != true and (isnull(['status.code']) or tolower(['status.code']) != "ok"))}

  defp severity(q, fields) do
    if levels = Common.levels(q) do
      named =
        either(
          known(@levels, fields),
          &"tolower(tostring(#{&1})) in (#{Enum.map_join(levels, ", ", fn l -> string(l) end)})"
        )

      numbers =
        "severity_number >= #{q.min_severity || 0} and severity_number <= #{q.max_severity || 24}"

      if "severity_number" in fields,
        do: "((#{numbers}) or (isnull(severity_number) and #{named}))",
        else: named
    end
  end
end
