defmodule Ket.Grafana.Export do
  @moduledoc """
  A saved dashboard as Grafana dashboard JSON (26 §19.1, #560), over Ket's data sources (26 §17.1).

  | Tile | Panel |
  |---|---|
  | `metric`, `trace_stats` and `log_volume` | `timeseries`, `stat` or `table` (the tile's `viz.mode`) with PromQL, TraceQL or LogQL targets; node metrics and OTel names become their Prometheus names |
  | `log_stream` / `trace_list` | `logs` / `table` with a Tempo search |
  | `node_status` / `top_processes` | `state-timeline` / `table` over Prometheus |
  | `web_vitals` | `stat` with a TraceQL p75 per vital |
  | `external` | its query on a data source of the connector's kind |
  | `insight`, `stat`, `view`, `query` | an Infinity panel that posts to `insights.frame`, or the Ket plugin's (`target_plugin: "ket"`) |
  | `text`, and what has no Grafana form (`widget`, `action`) | `text` |

  The grid doubles in width (12 to 24 columns) and a Ket row is 8/3 Grafana rows. Every panel keeps its tile in a
  `ket` field with a hash of its queries, and the dashboard its variables, so `Ket.Grafana.Import` gives the same
  dashboard back as long as the panel's queries were not changed.

  An imported dashboard starts from the JSON it came from (`dashboards.grafana`): panels whose tile did not change
  come out as they went in, a changed tile overlays its title, size, queries or display on the original panel, and
  tiles added since are exported as above.

  `notes` says what a panel cannot carry (a federated source, a node label filter, a widget).
  """

  alias Ket.Grafana.Generate
  alias Ket.Insights.{Dashboards, ObsTiles, Saved}
  alias Ket.{Integrations, Krm}
  alias Ket.Krm.Metrics
  alias Ket.Obs.PromQL

  @infinity "yesoreyeram-infinity-datasource"
  @plugin "ket-ket-datasource"
  @ds %{
    "prom" => {"prometheus", "Prometheus", "Ket Prometheus"},
    "loki" => {"loki", "Loki", "Ket Loki"},
    "tempo" => {"tempo", "Tempo", "Ket Tempo"},
    "infinity" => {@infinity, "Infinity", "Ket Infinity"},
    "ket" => {@plugin, "Ket", "Ket"}
  }
  @lang_ds %{"promql" => "prom", "logql" => "loki", "traceql" => "tempo"}
  @severities [
    {21, "fatal"},
    {17, "error"},
    {13, "warn"},
    {9, "info"},
    {5, "debug"},
    {1, "trace"}
  ]
  @vitals ~w(lcp inp cls fcp ttfb)
  @units %{"1" => "percentunit", "By" => "bytes", "s" => "s", "Cel" => "celsius"}
  @content ~w(type text insight_id query widget action config viz lock)
  @palette_base "green"

  @typedoc """
  What an export needs besides the dashboard: `datasource` `:inputs` (asked for when Grafana imports the file) or
  `:provisioned` (the uids Ket provisions, 26 §17.1), `target_plugin` `:infinity` or `:ket`, `base_url` (Ket's
  public URL or nil), `monitors` (`krm_` id to name), `metrics` (OTel name to Prometheus families), `insights` (id to
  query) and `connectors` (name to kind).
  """
  @type ctx :: %{
          env_id: String.t(),
          datasource: :inputs | :provisioned,
          target_plugin: :infinity | :ket,
          base_url: String.t() | nil,
          monitors: map(),
          metrics: map(),
          insights: map(),
          connectors: map()
        }

  @doc """
  Dashboard `d` of env target `target` as Grafana JSON: `{:ok, %{dashboard, filename, notes}}`, notes
  `[%{tile_id, title, note}]`. `opts`: `:datasource`, `:target_plugin`, and the metric reader's `:conn` and `:database`.
  """
  @spec run(Dashboards.t(), map(), keyword()) :: {:ok, map()}
  def run(d, target, opts \\ []) do
    ctx = context(d.tiles, target, opts)
    {json, notes} = build(d, Dashboards.grafana(d), ctx)

    {:ok, %{dashboard: json, filename: filename(d.name), notes: notes}}
  end

  defp context(tiles, target, opts) do
    %{
      env_id: target.env_id,
      datasource: opts[:datasource] || :inputs,
      target_plugin: opts[:target_plugin] || :infinity,
      base_url: Keyword.get(Application.get_env(:ket, :boot, []), :public_url),
      monitors: monitors(target.env_id),
      metrics: metrics(tiles, target.env_id, opts),
      insights: insights(tiles, target.project_id),
      connectors: connectors(tiles, target)
    }
  end

  defp monitors(env_id) do
    case Krm.list_monitors([env_id], limit: 200) do
      {:ok, {rows, _next}} -> Map.new(rows, &{&1.id, &1.name})
      _ -> %{}
    end
  end

  # the metric catalog only when an OTel metric tile needs its Prometheus name; unreadable: the name's best guess
  defp metrics(tiles, env_id, opts) do
    if Enum.any?(
         tiles,
         &(&1["type"] == "metric" and &1["config"]["name"] != nil and
             &1["config"]["signal"] != "krm")
       ) do
      now = DateTime.utc_now()
      window = %{from: DateTime.add(now, -7, :day), to: now}

      case PromQL.names(env_id, window, Keyword.take(opts, [:conn, :database])) do
        {:ok, names} -> names
        _ -> %{}
      end
    else
      %{}
    end
  end

  defp insights(tiles, project_id) do
    for %{"insight_id" => id} <- tiles, {:ok, i} <- [Saved.get(project_id, id)], into: %{} do
      {id, i.query}
    end
  end

  defp connectors(tiles, target) do
    for %{"type" => "external", "config" => %{"connector" => name}} <- tiles,
        {:ok, i} <- [Integrations.get(target, name)],
        into: %{} do
      {name, i.kind}
    end
  end

  defp filename(name) do
    slug = name |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, "-") |> String.trim("-")
    if(slug == "", do: "dashboard", else: String.slice(slug, 0, 80)) <> ".json"
  end

  @doc "The Grafana JSON of `d` (`grafana`: what its import kept, or nil) and its notes."
  @spec build(Dashboards.t(), map() | nil, ctx()) :: {map(), [map()]}
  def build(d, grafana, ctx) do
    g = own(grafana || %{})
    {panels, notes} = panels(d.tiles, g, ctx)
    kept = g["dashboard"] || %{}

    json =
      if(kept == %{}, do: fresh(d), else: kept)
      |> Map.merge(%{
        "title" => if(g["name"] == d.name, do: g["title"], else: d.name),
        "panels" => panels,
        "templating" => templating(d, g, ctx),
        "ket" => ket(d)
      })
      |> then(
        &if d.description in [nil, kept["description"]],
          do: &1,
          else: Map.put(&1, "description", d.description)
      )
      |> times(d, g)
      |> url_variable(ctx)
      |> inputs(ctx)

    {if(kept != %{} and not Map.has_key?(kept, "ket"), do: Map.delete(json, "ket"), else: json),
     notes}
  end

  # an import of a Ket export: its variables and data sources are written anew
  defp own(%{"dashboard" => %{"ket" => _} = kept} = g),
    do: %{g | "dashboard" => Map.drop(kept, ~w(templating __inputs __requires))}

  defp own(g), do: g

  defp fresh(d),
    do:
      %{
        "uid" => d.id,
        "tags" => ["ket"],
        "timezone" => "browser",
        "schemaVersion" => 39,
        "editable" => true,
        "graphTooltip" => 1,
        "annotations" => %{"list" => []},
        "links" => []
      }
      |> put("description", d.description)

  # what an import reads back as it was (`Ket.Grafana.Import`)
  defp ket(d),
    do: %{
      "variables" => d.variables || %{},
      "live" => d.live,
      "live_step" => d.live_step,
      "live_window_s" => d.live_window_s
    }

  # an imported dashboard's own time and refresh stay until its range changes
  defp times(json, d, g) do
    vars = d.variables || %{}

    if g["range"] != nil and g["range"] == vars["range"] and not d.live and
         Map.has_key?(json, "time") do
      json
    else
      Map.merge(json, %{
        "time" => time(d, vars),
        "refresh" => if(d.live, do: "#{max(d.live_step, 5)}s", else: "")
      })
    end
  end

  defp time(%{live: true} = d, _vars),
    do: %{"from" => "now-#{div(d.live_window_s, 60)}m", "to" => "now"}

  defp time(_d, %{"date_from" => from} = v) when is_binary(from),
    do: %{"from" => from, "to" => v["date_to"] || "now"}

  defp time(_d, v), do: %{"from" => "now-" <> (v["range"] || "7d"), "to" => "now"}

  # ---- layout ----

  defp panels(tiles, g, ctx) do
    kept = g["panels"] || %{}
    ids = MapSet.new(tiles, & &1["id"])
    intact? = g["order"] != nil and g["order"] == Enum.map(tiles, &[&1["id"], &1["w"], &1["h"]])

    {out, notes} =
      tiles
      |> Enum.reject(&copy?(&1, kept, ids))
      |> Enum.map_reduce([], fn t, notes ->
        case kept[t["id"]] do
          %{"panel" => p, "tile" => t0} ->
            {overlay(p, t0, t, ctx), notes}

          k ->
            {p, ns} = panel(t, ctx)
            title = t["title"] || t["type"]

            {p |> signed(t) |> put("id", k["id"]),
             notes ++ Enum.map(ns, &%{tile_id: t["id"], title: title, note: &1})}
        end
      end)

    placed? = Enum.all?(out, &match?(%{"gridPos" => %{"x" => _, "y" => _}}, &1))
    {out |> numbered() |> place(intact? and placed?) |> nest(), notes}
  end

  # an unchanged copy of a repeated panel: Grafana makes it again from the original
  defp copy?(t, kept, ids) do
    case kept[t["id"]] do
      %{"copy_of" => of, "tile" => t0} -> of in ids and same?(t0, t, ["title" | @content])
      _ -> false
    end
  end

  defp same?(a, b, keys), do: Enum.all?(keys, &(blank(a[&1]) == blank(b[&1])))
  defp blank(v) when v in ["", %{}, []], do: nil
  defp blank(v), do: v

  defp overlay(p, t0, t, ctx) do
    p
    |> then(&if same?(t0, t, @content), do: &1, else: changed(&1, t0, t, ctx))
    |> then(&if same?(t0, t, ["title"]), do: &1, else: Map.put(&1, "title", t["title"] || ""))
    |> then(fn p ->
      pos = p["gridPos"] || %{}

      # a repeated panel keeps the width Grafana splits between its copies
      if same?(t0, t, ~w(w h)),
        do: Map.put(p, "gridPos", Map.merge(size(t), pos)),
        else: Map.put(p, "gridPos", Map.merge(pos, size(t)))
    end)
  end

  defp changed(%{"type" => "row"} = p, _t0, t, _ctx),
    do: Map.put(p, "title", t["text"] |> to_string() |> String.replace(~r/\A#+\s*/, ""))

  defp changed(p, t0, t, ctx) do
    {native, _notes} = panel(t, ctx)
    same_query? = same?(t0, t, @content -- ["viz"])

    fields =
      Map.merge(p["fieldConfig"] || %{}, native["fieldConfig"] || %{}, fn
        "defaults", a, b -> deep(a, b)
        # overrides of queries that are gone would hide the new ones
        _k, a, _b -> a
      end)

    cond do
      same_query? and native["type"] == p["type"] ->
        Map.put(p, "fieldConfig", fields)

      same_query? ->
        Map.merge(p, native |> Map.take(~w(type options)) |> Map.put("fieldConfig", fields))

      true ->
        p |> Map.drop(~w(transformations)) |> Map.merge(Map.delete(native, "gridPos"))
    end
  end

  defp deep(%{} = a, %{} = b), do: Map.merge(a, b, fn _k, x, y -> deep(x, y) end)
  defp deep(_a, b), do: b

  defp numbered(panels) do
    next = panels |> Enum.map(&int(&1["id"])) |> Enum.max(fn -> 0 end)

    panels
    |> Enum.map_reduce({MapSet.new(), next}, fn p, {seen, n} ->
      id = p["id"]

      if is_integer(id) and id not in seen,
        do: {p, {MapSet.put(seen, id), n}},
        else: {Map.put(p, "id", n + 1), {MapSet.put(seen, n + 1), n + 1}}
    end)
    |> elem(0)
  end

  defp int(n) when is_integer(n), do: n
  defp int(_), do: 0

  # where the tiles kept their order and sizes the panels keep their places; else they flow as the tiles do
  defp place(panels, true), do: panels

  defp place(panels, false) do
    ids = Enum.map(panels, & &1["id"])
    panels |> Generate.layout() |> Enum.zip_with(ids, &Map.put(&1, "id", &2))
  end

  # a collapsed row holds its panels
  defp nest(panels) do
    panels
    |> Enum.reduce([], fn
      %{"type" => "row"} = p, acc ->
        [p | acc]

      p, [%{"type" => "row", "collapsed" => true} = row | acc] ->
        [Map.update(row, "panels", [p], &(&1 ++ [p])) | acc]

      p, acc ->
        [p | acc]
    end)
    |> Enum.reverse()
  end

  @doc "A tile's size on Grafana's 24-column grid of 30 px rows."
  @spec size(map()) :: map()
  def size(t), do: %{"w" => (t["w"] || 6) * 2, "h" => round((t["h"] || 3) * 8 / 3)}

  # a native panel with its place and the tile it came from
  defp signed(p, t) do
    p
    |> Map.put("title", t["title"] || p["title"] || "")
    |> Map.put("gridPos", size(t))
    |> then(&Map.put(&1, "ket", %{"tile" => t, "hash" => signature(&1)}))
  end

  @doc "The hash of what a panel shows (its type and queries): a Ket panel whose hash still fits is its tile."
  @spec signature(map()) :: String.t()
  def signature(p) do
    targets =
      for %{} = t <- List.wrap(p["targets"]) do
        t["expr"] || t["query"] || field(t["url_options"], "data") ||
          Map.drop(t, ["datasource"])
      end

    text = if p["type"] == "text", do: field(p["options"], "content")
    [p["type"], targets, text] |> Generate.hash() |> binary_part(0, 16)
  end

  # an import hashes panels of any shape
  defp field(%{} = m, key), do: m[key]
  defp field(_, _key), do: nil

  # ---- tiles as panels ----

  @doc "Tile `t` as a panel (without id and place) and what the panel does not carry."
  @spec panel(map(), ctx()) :: {map(), [String.t()]}
  def panel(%{"type" => "text"} = t, _ctx), do: {text(t["text"]), []}

  def panel(%{"type" => type} = t, ctx) when type in ["insight", "stat", "view", "query"],
    do: insight(t, ctx)

  def panel(%{"type" => "widget"} = t, ctx),
    do:
      {text(note("Ket widget `#{t["widget"]}`", ctx)),
       ["a Ket widget has no Grafana panel: exported as a note"]}

  def panel(%{"type" => "action"} = t, ctx),
    do:
      {text(note("Ket action `#{t["action"]["job"]}`", ctx)),
       ["an action button runs in Ket only: exported as a note"]}

  def panel(%{"type" => "unsupported", "config" => c} = t, ctx) do
    ds = Map.get(@lang_ds, c["language"], "prom")
    p = chart(t, [target(ctx, ds, c["query"] || "", nil)], %{})
    {p, ["Ket could not run this query (#{c["reason"]}): exported as it was"]}
  end

  def panel(%{"type" => "external", "config" => c} = t, ctx) do
    kind = Map.get(ctx.connectors, c["connector"], external_kind(c["op"]))
    ds = %{"prometheus" => "prom", "loki" => "loki", "tempo" => "tempo"}[kind] || "prom"

    note = [
      "queries the connector #{c["connector"]} in Ket: pick that #{kind} data source when Grafana imports the file"
    ]

    case c["op"] do
      "logs" ->
        {logs([target(ctx, ds, c["query"], nil)]), note}

      op when op in ["search", "trace"] ->
        {traces([search(ctx, ds, c["query"], c["limit"])]), note}

      _ ->
        {chart(t, [target(ctx, ds, c["query"], nil)], %{}), note}
    end
  end

  def panel(%{"type" => type} = t, ctx) do
    if type not in ObsTiles.types(),
      do: raise(ArgumentError, "tile type #{inspect(type)} has no Grafana panel")

    c = t["config"] || %{}
    {p, notes} = obs(type, c, t, ctx)
    {p, remote(c) ++ notes}
  end

  defp external_kind("logs"), do: "loki"
  defp external_kind(op) when op in ["search", "trace"], do: "tempo"
  defp external_kind(_), do: "prometheus"

  defp remote(%{"source" => s}) when s not in [nil, "all", "local"],
    do: ["reads the source #{s} in Ket: exported over Ket's own data"]

  defp remote(_c), do: []

  # --- metrics

  defp obs("metric", %{"queries" => [_ | _] = qs}, t, ctx),
    do: {chart(t, targets(qs, ctx), %{}), []}

  defp obs("metric", %{"promql" => q} = c, t, ctx) when is_binary(q),
    do: {chart(t, [target(ctx, "prom", q, c["legend"])], %{}), []}

  defp obs("metric", %{"signal" => "krm"} = c, t, ctx) do
    m = Enum.find(Metrics.catalog()["metrics"], &(&1["name"] == c["name"])) || %{}
    name = m["prometheus"] || Generate.prom(c["name"], "", "gauge")
    by = Enum.map(c["by"] || [], &label/1)
    sel = matchers(c["matchers"], ctx)
    expr = krm(c["aggregation"] || "avg", name, sel, by)
    unit = if c["aggregation"] == "rate" and m["unit"] == "By", do: "Bps", else: @units[m["unit"]]

    {chart(t, [target(ctx, "prom", expr, legend(by))], %{"unit" => unit || "short"}), []}
  end

  defp obs("metric", c, t, ctx) do
    by = Enum.map(c["by"] || [], &label/1)
    sel = matchers(c["matchers"], ctx)

    {families, notes} =
      case ctx.metrics[c["name"]] do
        [_ | _] = fams ->
          {fams, []}

        _ ->
          {[%{prom: Generate.prom(c["name"], "", "gauge"), part: :value}],
           [
             "no #{c["name"]} points in the last 7 days: its Prometheus name is a guess, without the unit"
           ]}
      end

    expr = otel(c["aggregation"] || "sum", families, sel, by)
    {chart(t, [target(ctx, "prom", expr, legend(by))], %{}), notes}
  end

  # --- logs

  defp obs("log_volume", %{"logql" => q} = c, t, ctx) when is_binary(q),
    do: {chart(t, [target(ctx, "loki", q, c["legend"])], %{}), []}

  defp obs("log_volume", c, t, ctx) do
    by =
      %{"service" => ["service_name"], "none" => [], "source" => ["source"]}[c["breakdown"]] ||
        ["level"]

    expr = "sum#{by(by)} (count_over_time(#{log_query(c)} [$__auto]))"
    t = Map.put(t, "viz", Map.put_new(t["viz"] || %{}, "mode", "stacked"))
    {chart(t, [target(ctx, "loki", expr, legend(by))], %{"unit" => "short"}), []}
  end

  defp obs("log_stream", c, _t, ctx) do
    q = if is_binary(c["logql"]), do: c["logql"], else: log_query(c)
    {logs([ctx |> target("loki", q, nil) |> put("maxLines", c["limit"])]), []}
  end

  # --- traces

  defp obs("trace_stats", %{"traceql" => q} = c, t, ctx) when is_binary(q),
    do: {chart(t, [target(ctx, "tempo", q, c["legend"])], %{}), []}

  defp obs("trace_stats", c, t, ctx) do
    by =
      %{"service" => " by (resource.service.name)", "span_name" => " by (name)"}[c["breakdown"]] ||
        ""

    err = spans(Map.put(c, "status", "error"))

    p =
      chart(
        t,
        [
          target(ctx, "tempo", "#{spans(c)} | rate()#{by}", if(by == "", do: "spans/s")),
          target(ctx, "tempo", "#{err} | rate()#{by}", if(by == "", do: "errors/s")),
          target(
            ctx,
            "tempo",
            "#{spans(c)} | quantile_over_time(duration, .95)#{by}",
            if(by == "", do: "p95")
          )
        ],
        %{"unit" => "reqps"}
      )

    {put_in(p, ["fieldConfig", "overrides"], [
       %{
         "matcher" => %{"id" => "byFrameRefID", "options" => "C"},
         "properties" => [
           %{"id" => "unit", "value" => "s"},
           %{"id" => "custom.axisPlacement", "value" => "right"}
         ]
       }
     ]), []}
  end

  defp obs("trace_list", c, _t, ctx) do
    q = if is_binary(c["traceql"]), do: c["traceql"], else: spans(c)
    p = traces([search(ctx, "tempo", q, c["limit"])])

    if c["order"] == "slowest",
      do:
        {put_in(p, ["options", "sortBy"], [%{"displayName" => "Duration", "desc" => true}]), []},
      else: {p, []}
  end

  defp obs("web_vitals", c, _t, ctx) do
    where =
      for {k, attr} <- [
            {"page", "url.path"},
            {"device", "device.type"},
            {"country", "geo.country.iso_code"}
          ],
          v = c[k],
          do: " && span.#{attr} #{eq(v)} #{str(v)}"

    targets =
      for v <- @vitals,
          do:
            target(
              ctx,
              "tempo",
              ~s[{ name = "web_vital.#{v}"#{where} } | quantile_over_time(span.web_vital.value, .75)],
              String.upcase(v)
            )

    p = chart(%{"viz" => %{"mode" => "value"}}, targets, %{"unit" => "ms"})

    {put_in(p, ["fieldConfig", "overrides"], [
       %{
         "matcher" => %{"id" => "byFrameRefID", "options" => "C"},
         "properties" => [
           %{"id" => "unit", "value" => "none"},
           %{"id" => "decimals", "value" => 2}
         ]
       }
     ]), []}
  end

  # --- nodes

  defp obs("node_status", c, _t, ctx) do
    up = Generate.prom("system.uptime", "s", "gauge")
    sel = matchers(monitor(c), ctx)
    targets = [target(ctx, "prom", "count by (monitor) (#{up}#{sel})", "{{monitor}}")]

    notes =
      if c["state"] || c["label"],
        do: ["Grafana has no node states or labels: every node is shown"],
        else: []

    {%{
       "type" => "state-timeline",
       "datasource" => hd(targets)["datasource"],
       "targets" => refs(targets),
       "fieldConfig" => %{
         "defaults" => %{
           "unit" => "short",
           "color" => %{"mode" => "thresholds"},
           "thresholds" => %{
             "mode" => "absolute",
             "steps" => [%{"color" => @palette_base, "value" => nil}]
           }
         },
         "overrides" => []
       },
       "options" => %{"showValue" => "never", "mergeValues" => true}
     }, notes}
  end

  defp obs("top_processes", c, _t, ctx) do
    memory? = c["by"] == "memory"

    name =
      if memory?,
        do: Generate.prom("process.memory.usage", "By", "gauge"),
        else: Generate.prom("process.cpu.utilization", "1", "gauge")

    expr =
      "topk(#{c["limit"] || 10}, max by (monitor, process_name, process_pid) (#{name}#{matchers(monitor(c), ctx)}))"

    {chart(
       %{"viz" => %{"mode" => "table"}},
       [target(ctx, "prom", expr, nil)],
       %{"unit" => if(memory?, do: "bytes", else: "percentunit")}
     ), []}
  end

  defp monitor(%{"monitor" => m}) when is_binary(m) and m != "", do: [["monitor", "=~", m]]
  defp monitor(_c), do: []

  # --- insights

  defp insight(t, ctx) do
    q = if t["type"] == "query", do: t["query"], else: ctx.insights[t["insight_id"]] || %{}
    kind = (t["viz"] || %{})["type"] || get_in(q, ["viz", "type"])
    trend? = q["kind"] in [nil, "trends"] and kind not in ["table", "number"]
    target = frame(asked(t, q), trend?, ctx)

    p =
      cond do
        t["type"] == "stat" -> chart(mode("value"), [target], %{"unit" => "short"})
        trend? -> chart(mode(kind), [target], %{"unit" => "short"})
        true -> chart(mode("table"), [target], %{})
      end

    {Map.delete(p, "transformations"), view_note(t)}
  end

  defp asked(%{"insight_id" => id}, _q) when id != nil, do: %{"insight_id" => id}

  defp asked(_t, %{"kind" => "sql"} = q),
    do: %{"sql" => q |> Map.take(~w(query dialect)) |> Map.merge(sql_params(q))}

  defp asked(_t, q), do: %{"ast" => Map.delete(q, "viz")}

  defp mode(m) when m in ~w(bar area stacked value table), do: %{"viz" => %{"mode" => m}}
  defp mode(_), do: %{}

  defp view_note(%{"type" => "view"}),
    do: ["a view's transform runs in Ket only: exported as its table"]

  defp view_note(_t), do: []

  defp sql_params(%{"params" => %{} = ps}) when ps != %{},
    do: %{"params" => Map.new(ps, fn {k, p} -> {k, (is_map(p) && p["default"]) || nil} end)}

  defp sql_params(_q), do: %{}

  # `insights.frame` over Grafana's range: long (time, series, value) for a trend, else the insight's own columns
  defp frame(ask, trend?, %{target_plugin: :ket} = ctx),
    do: %{
      "datasource" => ds("ket", ctx),
      "queryType" => "frame",
      "frame" => if(trend?, do: Map.put(ask, "shape", "long"), else: ask)
    }

  defp frame(ask, trend?, ctx) do
    body = if trend?, do: Map.put(ask, "shape", "long"), else: ask
    # Grafana fills the unquoted built-ins, so the last fields are written by hand
    data =
      String.replace_suffix(Generate.encode(body), "}", "") <>
        ~s(,"from":${__from},"to":${__to},"interval_ms":${__interval_ms},"records":true})

    %{
      "datasource" => ds("infinity", ctx),
      "type" => "json",
      "source" => "url",
      "parser" => "backend",
      "format" => if(trend?, do: "timeseries", else: "table"),
      "url" => "#{ctx.base_url || "${ket_url}"}/api/v1/environments/#{ctx.env_id}/insights/frame",
      "url_options" => %{
        "method" => "POST",
        "body_type" => "raw",
        "body_content_type" => "application/json",
        "data" => data
      },
      "root_selector" => "records",
      "columns" =>
        if(trend?,
          do: [
            %{"selector" => "Time", "text" => "time", "type" => "timestamp_epoch"},
            %{"selector" => "Series", "text" => "series", "type" => "string"},
            %{"selector" => "Value", "text" => "value", "type" => "number"}
          ],
          else: []
        )
    }
  end

  # ---- queries ----

  defp krm("p95", m, sel, by),
    do: "avg#{by(by)} (quantile_over_time(0.95, #{m}#{sel}[$__rate_interval]))"

  defp krm("rate", m, sel, by), do: "avg#{by(by)} (rate(#{m}#{sel}[$__rate_interval]))"
  defp krm("increase", m, sel, by), do: "avg#{by(by)} (increase(#{m}#{sel}[$__rate_interval]))"
  defp krm("last", m, sel, by), do: "avg#{by(by)} (#{m}#{sel})"
  defp krm(agg, m, sel, by), do: "#{agg}#{by(by)} (#{m}#{sel})"

  # a histogram's points are its mean, as `obs.tile` reads them
  defp otel(agg, fams, sel, by) do
    part = fn p -> Enum.find_value(fams, &if(&1.part == p, do: &1.prom)) end
    {sum, count} = {part.(:sum), part.(:count)}

    cond do
      sum == nil ->
        "#{agg}#{by(by)} (#{part.(:value) || hd(fams).prom}#{sel})"

      agg == "count" ->
        "sum#{by(by)} (#{count}#{sel})"

      agg == "sum" ->
        "sum#{by(by)} (#{sum}#{sel})"

      true ->
        "sum#{by(by)} (rate(#{sum}#{sel}[$__rate_interval])) / sum#{by(by)} (rate(#{count}#{sel}[$__rate_interval]))"
    end
  end

  defp by([]), do: ""
  defp by(labels), do: " by (#{Enum.join(labels, ", ")})"
  defp legend([]), do: nil
  defp legend(labels), do: Enum.map_join(labels, " ", &"{{#{&1}}}")

  defp label("service.name"), do: "service_name"
  defp label(l), do: PromQL.Compile.label_name(l)

  defp matchers(ms, _ctx) when ms in [nil, []], do: ""

  defp matchers(ms, ctx) do
    inner =
      Enum.map_join(ms, ",", fn [l, op, v] ->
        v = if l == "monitor", do: names(v, op, ctx), else: v
        "#{label(l)}#{matcher_op(op, v)}#{str(v)}"
      end)

    "{#{inner}}"
  end

  # a param may be empty (every value), which only a regex matcher says
  defp matcher_op("=", v), do: eq(v)
  defp matcher_op("!=", v), do: if(param?(v), do: "!~", else: "!=")
  defp matcher_op(op, _v), do: op
  defp eq(v), do: if(param?(v), do: "=~", else: "=")
  defp param?(v), do: String.contains?(v, "${")

  # PromQL's monitor label is the name, a tile's the id
  defp names(v, op, ctx) do
    v
    |> String.split("|")
    |> Enum.map_join("|", fn id ->
      case ctx.monitors[id] do
        nil -> id
        name when op in ["=~", "!~"] -> String.replace(name, ~r/[.+*?()\[\]{}^$|\\]/, "\\\\\\0")
        name -> name
      end
    end)
  end

  defp str(s),
    do:
      "\"" <>
        (s |> to_string() |> String.replace("\\", "\\\\") |> String.replace("\"", "\\\"")) <> "\""

  defp log_query(c) do
    min = c["min_severity"]
    levels = for({n, l} <- @severities, is_integer(min) and n + 3 >= min, do: l) |> Enum.reverse()

    ms =
      if(c["service"], do: ["service_name#{eq(c["service"])}#{str(c["service"])}"], else: []) ++
        if(levels != [], do: [~s(level=~"#{Enum.join(levels, "|")}")], else: [])

    ms = if ms == [], do: [~s(level=~".+")], else: ms
    "{#{Enum.join(ms, ", ")}}" <> if(c["contains"], do: " |= #{str(c["contains"])}", else: "")
  end

  defp spans(c) do
    conds =
      [
        c["service"] && "resource.service.name #{eq(c["service"])} #{str(c["service"])}",
        c["span_name"] && "name #{eq(c["span_name"])} #{str(c["span_name"])}",
        c["status"] && "status = #{c["status"]}",
        c["min_duration_ms"] && "duration >= #{c["min_duration_ms"]}ms",
        c["max_duration_ms"] && "duration <= #{c["max_duration_ms"]}ms"
      ]
      |> Enum.filter(& &1)

    if conds == [], do: "{ }", else: "{ #{Enum.join(conds, " && ")} }"
  end

  # ---- panels ----

  defp targets(qs, ctx),
    do: Enum.map(qs, &target(ctx, @lang_ds[&1["lang"]], &1["query"], &1["legend"]))

  defp target(ctx, "tempo", q, legend),
    do:
      %{
        "datasource" => ds("tempo", ctx),
        "queryType" => "traceql",
        "query" => params(q),
        "metricsQueryType" => "range"
      }
      |> put("legendFormat", legend)

  defp target(ctx, "loki", q, legend),
    do:
      %{"datasource" => ds("loki", ctx), "queryType" => "range", "expr" => params(q)}
      |> put("legendFormat", legend)

  defp target(ctx, which, q, legend),
    do:
      %{"datasource" => ds(which, ctx), "expr" => params(q), "range" => true}
      |> put("legendFormat", legend)

  defp search(ctx, ds, q, limit),
    do:
      %{
        "datasource" => ds(ds, ctx),
        "queryType" => "traceql",
        "query" => params(q),
        "tableType" => "traces"
      }
      |> Map.put("limit", limit || 20)

  # an empty param is every value in Ket: `=` would ask Grafana for the empty one
  defp params(q), do: Regex.replace(~r/(?<![=!<>~])=(\s*"\$\{\w+\}")/, q || "", "=~\\1")

  defp ds(which, %{datasource: :provisioned, env_id: env}) do
    {type, _, _} = @ds[which]
    uids = Generate.ds_uids(env)

    uid =
      %{
        "prom" => uids.prom,
        "loki" => uids.loki,
        "tempo" => uids.tempo,
        "infinity" => "ket-infinity"
      }[which]

    %{"type" => type, "uid" => uid || "ket-#{env}"}
  end

  defp ds(which, _ctx), do: %{"type" => elem(@ds[which], 0), "uid" => "${#{input(which)}}"}

  defp input(which),
    do: "DS_KET_" <> String.upcase(if which == "prom", do: "prometheus", else: which)

  defp refs(targets),
    do:
      targets
      |> Enum.zip(~w(A B C D E F G H I J))
      |> Enum.map(fn {t, r} -> Map.put(t, "refId", r) end)

  @no_time %{"id" => "organize", "options" => %{"excludeByName" => %{"Time" => true}}}

  # a chart of the tile's display mode (`viz`): lines, areas, bars, a number or a table
  defp chart(t, targets, defaults) do
    viz = t["viz"] || %{}
    mode = viz["mode"] || "line"
    type = %{"value" => "stat", "table" => "table"}[mode] || "timeseries"

    defaults =
      defaults
      |> Map.merge(Map.take(viz, ~w(unit decimals min max)))
      |> put("thresholds", steps(viz["thresholds"]))
      |> put("custom", if(type == "timeseries", do: custom(mode, viz)))

    %{
      "type" => type,
      "datasource" => mixed(targets) || hd(targets)["datasource"],
      "targets" => targets |> Enum.map(&if(type == "table", do: instant(&1), else: &1)) |> refs(),
      "fieldConfig" => %{"defaults" => defaults, "overrides" => []},
      "options" => options(type, viz)
    }
    |> put("transformations", if(type == "table", do: [@no_time]))
  end

  defp mixed(targets) do
    if targets |> Enum.uniq_by(& &1["datasource"]) |> length() > 1,
      do: %{"type" => "datasource", "uid" => "-- Mixed --"}
  end

  # a table shows the newest value of each series
  defp instant(%{"range" => _} = t),
    do: Map.merge(t, %{"instant" => true, "range" => false, "format" => "table"})

  defp instant(t), do: t

  defp steps([_ | _] = ts),
    do: %{
      "mode" => "absolute",
      "steps" =>
        if(hd(ts)["value"] == nil,
          do: ts,
          else: [%{"color" => @palette_base, "value" => nil} | ts]
        )
    }

  defp steps(_), do: nil

  defp custom(mode, viz) do
    %{
      "drawStyle" => if(mode == "bar", do: "bars", else: "line"),
      "lineWidth" => 1,
      "fillOpacity" => %{"area" => 25, "stacked" => 25, "bar" => 80}[mode] || 0
    }
    |> put("stacking", if(mode == "stacked", do: %{"mode" => "normal"}))
    |> put("thresholdsStyle", if(viz["thresholds"], do: %{"mode" => "line"}))
  end

  defp options("stat", viz),
    do: %{
      "reduceOptions" => %{"calcs" => [calc(viz["calc"])], "values" => false},
      "graphMode" => "none"
    }

  defp options("table", _viz), do: %{"showHeader" => true}

  defp options(_type, _viz),
    do: %{
      "legend" => %{"displayMode" => "list", "placement" => "bottom", "showLegend" => true},
      "tooltip" => %{"mode" => "multi", "sort" => "desc"}
    }

  defp calc(c) when c in ~w(mean max min sum), do: c
  defp calc(_), do: "lastNotNull"

  defp logs(targets),
    do: %{
      "type" => "logs",
      "datasource" => hd(targets)["datasource"],
      "targets" => refs(targets),
      "options" => %{"showTime" => true, "wrapLogMessage" => true, "sortOrder" => "Descending"}
    }

  defp traces(targets),
    do: %{
      "type" => "table",
      "datasource" => hd(targets)["datasource"],
      "targets" => refs(targets),
      "fieldConfig" => %{"defaults" => %{}, "overrides" => []},
      "options" => %{"showHeader" => true}
    }

  defp text(md),
    do: %{"type" => "text", "options" => %{"mode" => "markdown", "content" => md || ""}}

  defp note(what, %{base_url: nil}), do: what <> " runs in Ket."
  defp note(what, %{base_url: base}), do: "#{what} runs in [Ket](#{base})."

  defp put(m, _k, nil), do: m
  defp put(m, k, v), do: Map.put(m, k, v)

  # ---- variables ----

  # an imported dashboard keeps its own variables with the values picked since; new params join them
  defp templating(d, g, ctx) do
    vars = d.variables || %{}
    params = vars["params"] || %{}
    was = get_in(g, ["variables", "params"]) || %{}
    kept = get_in(g, ["dashboard", "templating", "list"]) || []

    list =
      for v <- kept, v["name"] not in Map.keys(was) or Map.has_key?(params, v["name"]) do
        repicked(v, was[v["name"]], params[v["name"]])
      end

    known = MapSet.new(kept, & &1["name"])
    sources = vars["param_sources"] || %{}

    new =
      for {name, value} <- Enum.sort(params),
          name not in known,
          do: variable(name, value, sources[name], ctx)

    g |> get_in(["dashboard", "templating"]) |> Kernel.||(%{}) |> Map.put("list", list ++ new)
  end

  defp repicked(v, same, same), do: v

  defp repicked(v, _was, value),
    do: Map.put(v, "current", current(value, v["includeAll"] == true))

  defp variable(name, value, nil, _ctx) do
    v = if value in [nil, ""], do: ".*", else: to_string(value)

    %{
      "name" => name,
      "type" => "textbox",
      "query" => v,
      "current" => %{"text" => v, "value" => v}
    }
  end

  defp variable(name, value, %{"kind" => "options"} = s, _ctx) do
    Map.merge(picker(name, value, s), %{
      "type" => "custom",
      "query" => Enum.join(s["options"], ",")
    })
  end

  defp variable(name, value, s, ctx) do
    {which, query} = values_of(s)
    value = if s["kind"] == "krm_monitor", do: names(to_string(value), "=", ctx), else: value

    Map.merge(picker(name, value, s), %{
      "type" => "query",
      "datasource" => ds(which, ctx),
      "query" => query,
      "definition" => if(is_binary(query), do: query, else: ""),
      "refresh" => 2,
      "sort" => 1
    })
  end

  defp values_of(%{"kind" => "krm_monitor"}),
    do: {"prom", "label_values(#{Generate.prom("system.uptime", "s", "gauge")}, monitor)"}

  defp values_of(%{"kind" => "krm_label"} = s) do
    m = Enum.find(Metrics.catalog()["metrics"], &(&1["name"] == s["metric"])) || %{}

    {"prom",
     "label_values(#{m["prometheus"] || Generate.prom(s["metric"], "", "gauge")}, #{label(s["label"])})"}
  end

  defp values_of(%{"kind" => "loki_label"} = s),
    do:
      {"loki",
       %{
         "type" => 1,
         "label" => s["label"],
         "stream" => s["query"] || "",
         "refId" => "LokiVariableQueryEditor-VariableQuery"
       }}

  defp values_of(s) do
    q = if s["query"] in [nil, ""], do: "", else: s["query"] <> ", "
    {"prom", "label_values(#{q}#{s["label"]})"}
  end

  defp picker(name, value, s) do
    %{
      "name" => name,
      "multi" => s["multi"] == true,
      "includeAll" => true,
      "allValue" => ".*",
      "current" => current(value, true)
    }
    |> put("label", s["title"])
  end

  defp current(v, true) when v in [nil, ""], do: %{"text" => "All", "value" => "$__all"}
  defp current(nil, _all?), do: %{}

  defp current(v, _all?) do
    case v |> to_string() |> String.split("|") do
      [one] -> %{"text" => one, "value" => one}
      many -> %{"text" => many, "value" => many}
    end
  end

  # ---- data sources ----

  # Infinity panels without a public URL ask for Ket's address
  defp url_variable(json, %{base_url: nil} = _ctx) do
    if json["panels"] |> Jason.encode!() |> String.contains?("${ket_url}") and
         not Enum.any?(json["templating"]["list"], &(&1["name"] == "ket_url")) do
      url = "https://ket.example.com"

      update_in(
        json,
        ["templating", "list"],
        &(&1 ++
            [
              %{
                "name" => "ket_url",
                "label" => "Ket URL",
                "type" => "textbox",
                "query" => url,
                "current" => %{"text" => url, "value" => url}
              }
            ])
      )
    else
      json
    end
  end

  defp url_variable(json, _ctx), do: json

  # `__inputs`: the data sources Grafana asks for when the file is imported (its "export for sharing externally" form)
  defp inputs(json, %{datasource: :provisioned}), do: json

  defp inputs(json, _ctx) do
    text = Jason.encode!([json["panels"], json["templating"]])

    used =
      for {which, {type, plugin, label}} <- Enum.sort(@ds),
          String.contains?(text, "${#{input(which)}}") do
        %{
          "name" => input(which),
          "label" => label,
          "description" => "",
          "type" => "datasource",
          "pluginId" => type,
          "pluginName" => plugin
        }
      end

    all = Enum.uniq_by((json["__inputs"] || []) ++ used, & &1["name"])
    if all == [], do: json, else: Map.put(json, "__inputs", all)
  end
end
