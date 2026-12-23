defmodule Ket.Integrations.Obs.Honeycomb do
  @moduledoc """
  Kind `honeycomb` (21 §3.3–§3.4, #399), US and EU: Honeycomb's Query Data API answers aggregates only, so pulls,
  backfills and live queries give metrics; Honeycomb has no API that returns spans or log lines, and traces and logs
  come through the push guide. A query is created (`POST /1/queries/{dataset}`), run
  (`POST /1/query_results/{dataset}`) and polled (`GET /1/query_results/{dataset}/{id}`) until it is complete.

  The API needs an Enterprise plan and a key that may "Manage Queries and Columns" and "Run Queries"; it reads the last
  7 days, ranges of at most 6 hours stay exact to the minute, and 10 results may be created per minute.

  A metric is named by its calculation as Honeycomb writes it: `COUNT`, `P95(duration_ms)`. A `metric_range` also takes
  a column name with an `aggregation`. Export is OTLP/JSON with an ingest key of its own.
  """
  @behaviour Ket.Integrations.Kind
  @behaviour Ket.Integrations.Obs

  alias Ket.Integrations.Obs
  alias Ket.Integrations.Obs.{Common, Saas}
  alias Ket.Obs.Query

  @all ~w(traces logs metrics)
  @range %{
    "page_size" => 10_000,
    "max_range_s" => 21_600,
    "retention_days" => 7,
    "rate_limit" => "10 queries a minute"
  }
  # result groups per query; Honeycomb's maximum with series
  @groups 1000
  # Honeycomb allows a granularity of at least a thousandth of the range
  @steps 1000
  @calculation ~r/\A([A-Z][A-Z0-9_]*)(?:\((.+)\))?\z/s
  @ops %{"sum" => "SUM", "avg" => "AVG", "min" => "MIN", "max" => "MAX"}

  @matrix %{
    "push" => Obs.row(@all),
    "pull" => Obs.row(["metrics"], Map.delete(@range, "retention_days")),
    "federated" => Obs.row(["metrics"], Map.take(@range, ["rate_limit"])),
    "backfill" => Obs.row(["metrics"], @range),
    "export" => Obs.row(@all, %{"format" => "otlp"}),
    "verify" => []
  }

  @impl Ket.Integrations.Kind
  def meta,
    do: %{
      title: "Honeycomb",
      category: :observability,
      description:
        "Aggregates of Honeycomb's events pulled, backfilled and queried live as metrics; Ket's data sent by OTLP.",
      docs: "docs/admin/integrations/saas-observability.md"
    }

  @impl Ket.Integrations.Kind
  def config_schema do
    calculations = %{
      "aggregates" =>
        Saas.list_setting("Pulled aggregates", "Honeycomb calculations, e.g. P95(duration_ms)",
          default: ["COUNT", "P95(duration_ms)"]
        ),
      "breakdowns" =>
        Saas.list_setting("Split by", "Columns; each value is a series of its own",
          default: ["service.name"]
        )
    }

    Saas.config_schema(
      __MODULE__,
      [],
      calculations
      |> Saas.metric_properties(60)
      |> Map.merge(%{
        "region" => Saas.choice("Region", ["us", "eu"], "us"),
        "dataset" =>
          Common.text_setting("Dataset", "The dataset's slug; __all__ reads the environment",
            pattern: "^[A-Za-z0-9_.-]+$",
            default: "__all__",
            maxLength: 256
          ),
        "metrics_dataset" =>
          Common.text_setting("Metrics dataset", "Where Ket's metrics are sent",
            default: "ket-metrics",
            maxLength: 256
          ),
        "api_key" =>
          Saas.secret_setting(
            "Configuration key",
            "For reading; needs Manage Queries and Columns, and Run Queries"
          ),
        "ingest_key" => Saas.secret_setting("Ingest key", "For sending Ket's data")
      })
    )
  end

  @impl Ket.Integrations.Kind
  def capabilities, do: Obs.capabilities(@matrix)

  @impl Ket.Integrations.Kind
  def test(inst, _opts) do
    case request(inst, "GET", "1/auth") do
      {:ok, %{"api_key_access" => access} = auth} ->
        missing = for {k, name} <- permissions(), access[k] != true, do: name

        if missing == [],
          do: {:ok, %{"environment" => get_in(auth, ["environment", "name"])}},
          else:
            {:error,
             "the key may not #{Enum.join(missing, " or ")}: turn it on for the key in Honeycomb (Environment settings, API keys)"}

      {:ok, _} ->
        {:error, "the reply is not a Honeycomb API result: check the region"}

      other ->
        Saas.reachable(other, %{})
    end
  end

  defp permissions, do: [{"columns", "Manage Queries and Columns"}, {"queries", "Run Queries"}]

  @impl Ket.Integrations.Kind
  def health(inst, opts), do: with({:ok, _} <- test(inst, opts), do: :ok)

  @impl Ket.Integrations.Kind
  def sync(inst, args, opts), do: Obs.sync(__MODULE__, inst, args, opts)

  @impl Ket.Integrations.Obs
  def matrix, do: @matrix

  @impl Ket.Integrations.Obs
  def push_guide(inst, _opts) do
    Common.otlp_guide(
      "honeycomb",
      (inst && inst.config["export_endpoint"]) || host(inst),
      [
        {"x-honeycomb-team", "<HONEYCOMB_INGEST_KEY>"},
        {"x-honeycomb-dataset", if(inst, do: metrics_dataset(inst), else: "ket-metrics")}
      ],
      [
        "Honeycomb names the datasets of traces and logs after service.name; x-honeycomb-dataset counts for metrics only.",
        "Honeycomb's API gives no raw spans or log lines back: this guide is how both systems get them."
      ]
    )
  end

  @impl Ket.Integrations.Obs
  def pull(inst, req, _opts), do: page(inst, :pull, req)

  @impl Ket.Integrations.Obs
  def backfill(inst, req, _opts), do: page(inst, :backfill, req)

  @impl Ket.Integrations.Obs
  def encode(inst, signal, req) do
    with {:ok, key} <-
           Saas.secret(
             inst,
             "ingest_key",
             "Honeycomb, Environment settings, API keys, Ingest"
           ) do
      headers = [{"x-honeycomb-team", key}]

      headers =
        if signal == "metrics",
          do: headers ++ [{"x-honeycomb-dataset", metrics_dataset(inst)}],
          else: headers

      Saas.otlp_wire(inst, signal, req, host(inst), headers, protobuf: false)
    end
  end

  # --- reads --------------------------------------------------------------------------------------------------------

  # every calculation in one query: results are what Honeycomb counts
  defp page(inst, mode, %{signal: "metrics"} = req) do
    names = inst.config["aggregates"] || ["COUNT", "P95(duration_ms)"]
    by = inst.config["breakdowns"] || ["service.name"]
    queries = if names == [], do: [], else: [names]

    Saas.metric_page(inst, mode, req, queries, fn names, {from, to, _} = window ->
      with {:ok, calculations} <- calculations(names),
           {:ok, rows} <- run(inst, calculations, by, [], window) do
        series = rows |> Enum.uniq_by(&elem(&1, 0)) |> length()
        {if(series >= @groups, do: :more, else: :ok), points(rows, names, {from, to})}
      end
    end)
  end

  defp points(rows, names, {from, to}) do
    for {labels, t, values} <- rows,
        t >= from and t < to,
        {name, v} <- Enum.zip(names, values),
        is_number(v),
        do: Saas.point(name, labels, t, v)
  end

  defp calculations(names) do
    Enum.reduce_while(names, {:ok, []}, fn name, {:ok, acc} ->
      case calculation(name) do
        nil ->
          {:halt,
           {:error,
            "#{inspect(name)} is not a Honeycomb calculation: write COUNT or OP(column), e.g. P95(duration_ms)"}}

        c ->
          {:cont, {:ok, acc ++ [c]}}
      end
    end)
  end

  defp calculation(name) do
    case Regex.run(@calculation, name) do
      [_, op, column] -> %{"op" => op, "column" => column}
      [_, op] when op in ["COUNT", "CONCURRENCY"] -> %{"op" => op}
      _ -> nil
    end
  end

  # [{labels, ts_ms, [value of each calculation]}]
  defp run(inst, calculations, by, filters, {from, to, step}) do
    query = %{
      "calculations" => calculations,
      "breakdowns" => by,
      "filters" => filters,
      "filter_combination" => "AND",
      "granularity" => div(step, 1000),
      "start_time" => div(from, 1000),
      "end_time" => div(to, 1000),
      "limit" => @groups
    }

    path = "1/query_results/" <> dataset(inst)

    with {:ok, %{"id" => id}} <-
           request(inst, "POST", "1/queries/" <> dataset(inst), json: query),
         {:ok, %{"id" => result} = first} <-
           request(inst, "POST", path, json: %{"query_id" => id, "disable_series" => false}),
         {:ok, series} <- finished(inst, "#{path}/#{result}", first) do
      {:ok, for(s <- series, do: row(s, calculations, by))}
    else
      {:ok, _} -> {:error, "the reply is not a Honeycomb query result"}
      failure -> failure
    end
  end

  # the reply that creates a result may already hold it
  defp finished(inst, path, first) do
    again = fn -> with {:ok, reply} <- request(inst, "GET", path), do: result(reply) end
    with :pending <- result(first), do: Saas.poll(inst, again)
  end

  defp result(%{"complete" => true, "data" => %{"error" => e}}) when is_binary(e) and e != "",
    do: {:error, "Honeycomb: " <> String.slice(e, 0, 300)}

  defp result(%{"complete" => true} = r), do: {:ok, List.wrap(get_in(r, ["data", "series"]))}
  defp result(_), do: :pending

  defp row(%{"time" => time, "data" => data}, calculations, by) do
    labels = for k <- by, v = data[k], v not in [nil, ""], into: %{}, do: {k, Common.text(v)}
    {labels, ms(time), Enum.map(calculations, &data[name(&1)])}
  end

  defp name(%{"op" => op, "column" => column}), do: "#{op}(#{column})"
  defp name(%{"op" => op}), do: op

  defp ms(time) do
    case Common.iso_ns(time) do
      nil -> 0
      ns -> div(ns, 1_000_000)
    end
  end

  defp request(inst, method, path, opts \\ []) do
    with {:ok, key} <-
           Saas.secret(
             inst,
             "api_key",
             "reads need a configuration key (Honeycomb, Environment settings, API keys)"
           ) do
      inst
      |> Saas.at(host(inst))
      |> Common.request(method, path, Keyword.put(opts, :headers, %{"x-honeycomb-team" => key}))
      |> plan()
    end
  end

  # what Honeycomb answers a key of a plan without the Query Data API
  defp plan({:error, "authentication failed (HTTP 403)" <> _ = m}),
    do: {:error, m <> " (the Query Data API needs a Honeycomb Enterprise plan)"}

  defp plan(other), do: other

  defp host(%{config: %{"region" => "eu"}}), do: "https://api.eu1.honeycomb.io"
  defp host(_), do: "https://api.honeycomb.io"
  defp dataset(inst), do: inst.config["dataset"] || "__all__"
  defp metrics_dataset(inst), do: inst.config["metrics_dataset"] || "ket-metrics"

  # --- normalized queries -------------------------------------------------------------------------------------------

  @impl Ket.Integrations.Kind
  def query(inst, %Query.MetricRange{} = q, _opts) do
    # a coarser step where Honeycomb does not allow this one
    step = max(q.step_s, div(div(q.to_ms - q.from_ms, 1000), @steps) + 1) * 1000
    window = {div(q.from_ms, step) * step, (div(q.to_ms, step) + 1) * step, step}

    {calculation, own} = asked(q)

    with {:ok, filters} <- filters(q.matchers),
         {:ok, rows} <- run(inst, [calculation], q.by, own ++ filters, window) do
      rows
      |> Enum.group_by(&elem(&1, 0), fn {_, t, [v]} -> [t, v] end)
      |> Enum.map(fn {labels, points} -> {labels, Enum.sort(points)} end)
      |> then(&Saas.series(&1, length(&1) >= @groups))
    else
      failure -> Common.query_failed(failure)
    end
  end

  def query(inst, %Query.Labels{signal: "metrics", name: name} = q, _opts) do
    case name do
      n when n in [nil, "__name__"] -> columns(inst, n)
      column -> values(inst, column, q)
    end
  end

  def query(_inst, q, _opts) when is_struct(q) do
    {:error,
     "Honeycomb's API answers aggregates only, no spans or log lines: ask metric_range, or send the data to Ket too (the push guide)"}
  end

  def query(_inst, _q, _opts),
    do: {:error, "honeycomb answers normalized queries (Ket.Obs.Query)"}

  defp asked(%{name: name, aggregation: agg}) do
    case calculation(name) do
      nil when agg == "count" ->
        {%{"op" => "COUNT"}, [%{"column" => name, "op" => "exists"}]}

      nil ->
        {%{"op" => @ops[agg || "avg"], "column" => name}, []}

      c ->
        {c, []}
    end
  end

  defp filters(matchers) do
    if Enum.any?(matchers, fn {_, op, _} -> op not in ["=", "!="] end) do
      {:error, "Honeycomb filters have no regular expressions: use = or !="}
    else
      {:ok, for({k, op, v} <- matchers, do: %{"column" => k, "op" => op, "value" => v})}
    end
  end

  defp columns(inst, name) do
    case request(inst, "GET", "1/columns/" <> dataset(inst)) do
      {:ok, columns} when is_list(columns) ->
        keys = Enum.map(columns, & &1["key_name"])

        if name,
          do: {:ok, %{"values" => (inst.config["aggregates"] || ["COUNT"]) ++ keys}},
          else: {:ok, %{"names" => ["__name__" | keys]}}

      {:ok, _} ->
        {:ok, %{"names" => [], "values" => []}}

      failure ->
        Common.query_failed(failure)
    end
  end

  defp values(inst, column, q) do
    step = max(div(q.to_ms - q.from_ms, 1000), 60) * 1000

    case run(inst, [%{"op" => "COUNT"}], [column], [], {q.from_ms, q.to_ms, step}) do
      {:ok, rows} ->
        values = for {labels, _, _} <- rows, v = labels[column], uniq: true, do: v
        {:ok, %{"values" => Enum.sort(values)}}

      failure ->
        Common.query_failed(failure)
    end
  end
end
