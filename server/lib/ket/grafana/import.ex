defmodule Ket.Grafana.Import do
  @moduledoc """
  Grafana dashboard JSON as a Ket dashboard (26 §19.2, #560).

  `plan/2` reads the JSON (an exported file, `GET /api/dashboards/uid/<uid>`'s `{dashboard, meta}`, a v1 resource's
  `spec`, or a grafana.com download; the elements-based v2 schema is refused) and answers what the import would make:
  the tiles with a status each, the variables, the data sources it names and warnings. `attrs/3` turns a plan into
  `Ket.Insights.Dashboards.create/3` attributes. Nothing here writes.

    * **Data sources**: each one a panel names maps to `prometheus`, `loki`, `tempo` (Ket's own metrics, logs and
      traces answer the query), `ket` (panels that call `insights.frame`) or `skip`; the default follows its type.
    * **Panels**: Prometheus, Loki and Tempo panels become `metric`, `log_volume`, `log_stream`, `trace_stats` and
      `trace_list` tiles. Queries stay as they are written (`Ket.Obs.Tiles.Text` fills Grafana's variables) and are
      checked against Ket's subsets (21 §5). Status: `ok`; `approximate`, shown but not all of it (`notes` say what);
      `unsupported`, a query outside the subset (the tile keeps it and names the construct); `text`, a panel type
      Ket has no chart for, kept as a note.
    * **Rows** become heading tiles; a repeated panel or row is made once per current value of its variable.
    * **Variables**: `label_values()` queries, `custom`, `interval`, `textbox` and `constant` become params; the
      others are left out with a warning.
    * **Round trip**: the dashboard's other fields and every original panel are kept in `dashboards.grafana`, which
      `Ket.Grafana.Export` starts from. A panel Ket exported (`ket` field) becomes its tile again while its queries are
      unchanged.

  The JSON is untrusted input: every field is checked before use, unknown ones are only ever stored.
  """

  alias Ket.{Config, Egress, Error}
  alias Ket.Grafana.Export
  alias Ket.Obs.Tiles

  @max_tiles 50
  @max_panels 1000
  @max_queries 10
  @max_params 50
  @ranges [{"1h", 3600}, {"24h", 86_400}, {"7d", 604_800}, {"30d", 2_592_000}, {"90d", 7_776_000}]
  @units_s %{
    "s" => 1,
    "m" => 60,
    "h" => 3600,
    "d" => 86_400,
    "w" => 604_800,
    "M" => 2_592_000,
    "y" => 31_536_000
  }
  @modes %{
    "timeseries" => "line",
    "graph" => "line",
    "barchart" => "bar",
    "stat" => "value",
    "singlestat" => "value",
    "gauge" => "value",
    "bargauge" => "value",
    "table" => "table",
    "table-old" => "table",
    "state-timeline" => "line",
    "status-history" => "line",
    "trend" => "line"
  }
  @drawn %{
    "gauge" => "drawn as a number",
    "bargauge" => "drawn as numbers",
    "state-timeline" => "drawn as lines",
    "status-history" => "drawn as lines",
    "trend" => "drawn over time"
  }
  @ds_kinds %{
    "prometheus" => "prometheus",
    "grafana-amazonprometheus-datasource" => "prometheus",
    "grafana-azureprometheus-datasource" => "prometheus",
    "victoriametrics-metrics-datasource" => "prometheus",
    "loki" => "loki",
    "tempo" => "tempo",
    "yesoreyeram-infinity-datasource" => "ket",
    "ket-ket-datasource" => "ket"
  }
  @langs %{"prometheus" => "promql", "loki" => "logql", "tempo" => "traceql"}
  @internal ["-- Mixed --", "-- Dashboard --", "-- Grafana --", "grafana"]
  @calcs %{
    "mean" => "mean",
    "avg" => "mean",
    "max" => "max",
    "min" => "min",
    "sum" => "sum",
    "total" => "sum"
  }
  @ref ~r/\$\{(\w+)(?::[^}]*)?\}|\[\[(\w+)(?::[^\]]*)?\]\]|\$(\w+)/
  @tile_types ~w(insight text stat view query widget action external) ++
                Ket.Insights.ObsTiles.types()

  @doc "What a data source can map to."
  def mappings, do: ~w(prometheus loki tempo ket skip)

  # ---- reading ----

  @doc """
  The dashboard JSON behind `url`, fetched through `Ket.Egress` (`KET_GRAFANA_IMPORT_TIMEOUT_MS`,
  `KET_GRAFANA_IMPORT_MAX_KB`). A grafana.com dashboard page is read as its latest download.
  """
  @spec fetch(String.t()) :: {:ok, map()} | {:error, Error.t()}
  def fetch(url) do
    opts =
      [
        timeout: setting(:grafana_import_timeout_ms),
        max_body: setting(:grafana_import_max_kb) * 1024,
        overflow: :error,
        # an own Grafana usually sits on the private network; loopback and metadata addresses stay blocked
        allow_private: true
      ] ++ Application.get_env(:ket, __MODULE__, [])

    "GET"
    |> Egress.request(download(url), [{"accept", "application/json"}], "", opts)
    |> fetched(url)
  end

  @by_hand "save the dashboard's JSON file (Share or Export) and import that file"

  defp fetched({:ok, %{status: 200, body: body}}, url) do
    case Jason.decode(body) do
      {:ok, %{} = json} -> {:ok, json}
      _ -> bad("#{url} answered a page, not dashboard JSON: open it in Grafana, #{@by_hand}")
    end
  end

  defp fetched({:ok, %{status: s}}, url) when s in [301, 302, 303, 307, 308, 401, 403],
    do: bad("#{url} needs a sign-in (HTTP #{s}): open it in Grafana, #{@by_hand}")

  defp fetched({:ok, %{status: s}}, url),
    do: bad("#{url} answered HTTP #{s}: check the address, or import the dashboard's JSON file")

  defp fetched({:error, :too_large}, _url),
    do:
      bad(
        "the dashboard is larger than #{setting(:grafana_import_max_kb)} KB: raise KET_GRAFANA_IMPORT_MAX_KB"
      )

  defp fetched({:error, :timeout}, url),
    do:
      bad(
        "#{url} did not answer in #{setting(:grafana_import_timeout_ms)} ms: try again, raise KET_GRAFANA_IMPORT_TIMEOUT_MS or import the JSON file"
      )

  defp fetched({:error, {:blocked, _}}, _url),
    do:
      bad(
        "Ket does not connect to that address (loopback, link-local or metadata): import the dashboard's JSON file"
      )

  defp fetched({:error, reason}, url),
    do:
      bad(
        "cannot reach #{url} (#{reason(reason)}): check the address, or import the dashboard's JSON file"
      )

  defp setting(key),
    do: :ket |> Application.get_env(:boot, []) |> Keyword.get(key, Config.default(key))

  defp reason(:nxdomain), do: "no such host"
  defp reason(:invalid_url), do: "not an http(s) URL"
  defp reason(_), do: "connection failed"

  @doc false
  # https://grafana.com/grafana/dashboards/1860-node-exporter-full/ → its latest revision's JSON
  def download(url) do
    case Regex.run(
           ~r{\Ahttps?://(?:www\.)?grafana\.com/(?:grafana|api)/dashboards/(\d+)(?:[-/?#][^/]*)?/?\z},
           String.trim(url)
         ) do
      [_, id] -> "https://grafana.com/api/dashboards/#{id}/revisions/latest/download"
      _ -> String.trim(url)
    end
  end

  # the classic dashboard inside what people have: the file, an API answer or a v1 resource
  defp unwrap(%{"dashboard" => %{} = d}), do: unwrap(d)

  defp unwrap(%{"apiVersion" => v, "spec" => %{} = spec}) when is_binary(v), do: unwrap(spec)

  defp unwrap(%{"elements" => %{}}),
    do:
      bad(
        "this is Grafana's new schema (v2), which Ket does not read: in Grafana's export dialog choose the Classic model and import that file"
      )

  defp unwrap(%{"panels" => ps} = d) when is_list(ps), do: {:ok, d}
  # before schema 16 the panels sat in rows of twelfths
  defp unwrap(%{"rows" => rows} = d) when is_list(rows) do
    panels =
      rows
      |> Enum.filter(&is_map/1)
      |> Enum.flat_map(fn row ->
        head =
          if row["showTitle"] == true,
            do: [%{"type" => "row", "title" => row["title"], "collapsed" => false}],
            else: []

        head ++
          Enum.map(
            maps(row["panels"]),
            &Map.put_new(&1, "gridPos", %{"w" => num(&1["span"], 12) * 2, "h" => 8})
          )
      end)

    {:ok, d |> Map.delete("rows") |> Map.put("panels", panels)}
  end

  defp unwrap(_),
    do:
      bad(
        "this is not a Grafana dashboard (no panels): export one in Grafana with Share or Export, then import that JSON"
      )

  # ---- the plan ----

  @doc """
  What importing `json` makes. `opts`: `:datasources` (`%{key => mapping}`), `:values` (a function `(kind, query,
  label) -> [value]` that lists a variable's values, for repeats and first values) and `:check` (whether a tile can be
  saved, `Ket.Insights.Dashboards.check_tile/2` of the project).

  A planned tile is `%{key, section, panel_type, title, status, notes, construct, tile, ...}`; its `key` is the tile's
  id. Panels past #{@max_panels} are left out with a warning.
  """
  @spec plan(map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def plan(json, opts \\ [])

  def plan(json, opts) when is_map(json) do
    with {:ok, d} <- unwrap(json) do
      d = tidy(d)
      panels = d["panels"] |> flatten() |> Enum.take(@max_panels) |> Enum.map(&tidy_panel/1)
      sources = sources(d, panels, opts[:datasources] || %{})
      {vars, var_warnings} = variables(d, sources, opts[:values] || fn _, _, _ -> [] end)
      c = %{sources: sources, vars: vars, check: opts[:check] || fn _ -> :ok end}
      tiles = panels |> repeated(c) |> keyed() |> Enum.map(&planned(&1, c))
      ket = if is_map(d["ket"]), do: d["ket"], else: %{}

      {:ok,
       %{
         name: string(d["title"], "Grafana dashboard", 200),
         description: d["description"] |> string(nil, 1000) |> blank(),
         datasources: Map.values(sources) |> Enum.sort_by(& &1.key),
         tiles: tiles,
         variables: dashboard_variables(d, vars, ket),
         live: Map.take(ket, ~w(live live_step live_window_s)),
         warnings:
           var_warnings ++ too_many(d) ++ repeat_warnings(panels, c) ++ annotation_warning(d),
         source: Map.delete(d, "panels")
       }}
    end
  end

  def plan(_json, _opts), do: bad("a Grafana dashboard is a JSON object")

  @doc """
  The attributes of a dashboard with the planned tiles whose key is not in `skip`, named `name` when given; more than
  #{@max_tiles} tiles are refused.
  """
  @spec attrs(map(), [String.t()], String.t() | nil) :: {:ok, map()} | {:error, Error.t()}
  def attrs(plan, skip, name) do
    kept = Enum.reject(plan.tiles, &(&1.key in skip))
    keys = MapSet.new(kept, & &1.key)
    n = length(kept)

    cond do
      n == 0 ->
        bad("nothing is left to import: keep at least one tile")

      n > @max_tiles ->
        bad(
          "this dashboard makes #{n} tiles and a dashboard holds #{@max_tiles}: leave out at least #{n - @max_tiles} (skip), or import it in parts"
        )

      true ->
        title = plan.name
        name = blank(name) || title

        {:ok,
         Map.merge(live(plan.live), %{
           name: name,
           description: plan.description,
           tiles: Enum.map(kept, & &1.tile),
           variables: plan.variables,
           grafana: %{
             "dashboard" => plan.source,
             "name" => name,
             "title" => plan.source["title"] || title,
             "range" => plan.variables["range"],
             "variables" => plan.variables,
             "order" =>
               if(skip == [], do: Enum.map(kept, &[&1.tile["id"], &1.tile["w"], &1.tile["h"]])),
             "panels" => for(t <- kept, into: %{}, do: {t.key, kept_panel(t, keys)})
           }
         })}
    end
  end

  # Ket makes its own panels again, under the ids they had
  defp kept_panel(%{panel: nil} = t, _keys), do: %{"id" => t.original["id"]}

  # a copy of a repeated panel points at the original, or stands alone when that one was left out
  defp kept_panel(%{copy_of: of} = t, keys) when of != nil do
    if of in keys,
      do: %{"copy_of" => of, "tile" => t.tile},
      else: %{
        "panel" => Map.drop(t.panel, ~w(repeat repeatDirection maxPerRow)),
        "tile" => t.tile
      }
  end

  defp kept_panel(t, _keys), do: %{"panel" => t.original, "tile" => t.tile}

  defp live(l) do
    for {k, key} <- [
          {"live", :live},
          {"live_step", :live_step},
          {"live_window_s", :live_window_s}
        ],
        (k == "live" and is_boolean(l[k])) or is_integer(l[k]),
        into: %{},
        do: {key, l[k]}
  end

  # what the export reads back as it stands: a value of the wrong type would make every later export fail
  defp tidy(d) do
    d
    |> Map.update!("panels", &maps/1)
    |> only("__inputs", &is_list/1)
    |> only("templating", &is_map/1)
    |> then(fn d ->
      d = if d["__inputs"], do: Map.update!(d, "__inputs", &maps/1), else: d
      if d["templating"]["list"], do: update_in(d, ["templating", "list"], &maps/1), else: d
    end)
  end

  defp tidy_panel(p) do
    p =
      p
      |> only("gridPos", &is_map/1)
      |> only("fieldConfig", &is_map/1)
      |> only("panels", &is_list/1)
      |> only("maxPerRow", &(is_integer(&1) and &1 > 0))

    if p["gridPos"],
      do: %{
        p
        | "gridPos" =>
            Map.reject(p["gridPos"], fn {k, v} -> k in ~w(x y w h) and not cell?(v) end)
      },
      else: p
  end

  defp only(m, key, ok?), do: if(ok?.(m[key]), do: m, else: Map.delete(m, key))

  defp cell?(n), do: is_number(n) and abs(n) <= 100_000

  # ---- panels in order ----

  # rows, and the panels inside collapsed ones, as one list in reading order: `{panel, section}`
  defp flatten(panels) do
    panels
    |> Enum.with_index()
    |> Enum.sort_by(fn {p, i} ->
      {num(get(p, ["gridPos"])["y"], 0), num(get(p, ["gridPos"])["x"], 0), i}
    end)
    |> Enum.flat_map(fn {p, _i} -> opened(p) end)
  end

  # the export puts them back into their collapsed row
  defp opened(%{"type" => "row", "panels" => [_ | _] = ps} = row),
    do: [%{row | "panels" => []} | ps |> maps() |> Enum.reject(&(&1["type"] == "row"))]

  defp opened(p), do: [p]

  # `{panel (with the value filled in), original, repeat, copy?}`; a repeated row repeats its panels too. Lazy: a file
  # can ask for millions of copies, and only the first ones are made
  defp repeated(panels, c) do
    panels
    |> sections()
    |> Stream.flat_map(fn {row, children} ->
      row |> values(c) |> section(row, children, c)
    end)
    |> Enum.take(@max_panels)
  end

  defp section([], row, children, c),
    do:
      Stream.concat(
        for(r <- List.wrap(row), do: {r, r, 0}),
        Stream.flat_map(children, &copies(&1, c, %{}, 0))
      )

  defp section(vs, row, children, c) do
    vs
    |> Stream.with_index()
    |> Stream.flat_map(fn {v, n} ->
      Stream.flat_map([row | children], &section_copy(&1, row, v, n, c))
    end)
  end

  defp section_copy(row, row, v, n, _c), do: [{filled(row, row["repeat"], v), row, n}]
  defp section_copy(p, row, v, n, c), do: copies(p, c, %{row["repeat"] => v}, n)

  defp copies(p, c, scope, n) do
    p0 = Enum.reduce(scope, p, fn {k, v}, p -> filled(p, k, v) end)

    case values(p, c) do
      [] ->
        [{p0, p, n}]

      vs ->
        for {v, i} <- Enum.with_index(vs),
            do: {p0 |> filled(p["repeat"], v) |> share(length(vs)), p, n * length(vs) + i}
    end
  end

  # Grafana splits the row between horizontal copies, at most maxPerRow of them
  defp share(%{"repeatDirection" => "v"} = p, _n), do: p

  defp share(p, n) do
    w = max(div(24, min(n, num(p["maxPerRow"], 4))), 4)
    Map.update(p, "gridPos", %{"w" => w}, &Map.put(&1, "w", w))
  end

  defp values(%{"repeat" => name}, c) when is_binary(name) and name != "" do
    case c.vars[name] do
      %{value: v} when v not in ["", nil] -> v |> String.split("|") |> Enum.take(@max_tiles)
      %{values: vs} -> Enum.take(vs, @max_tiles)
      _ -> []
    end
  end

  defp values(_p, _c), do: []

  defp sections(panels) do
    panels
    |> Enum.chunk_while(
      {nil, []},
      fn
        %{"type" => "row"} = row, {prev, acc} -> {:cont, {prev, Enum.reverse(acc)}, {row, []}}
        p, {row, acc} -> {:cont, {row, [p | acc]}}
      end,
      fn {row, acc} -> {:cont, {row, Enum.reverse(acc)}, nil} end
    )
    |> Enum.reject(&(&1 == {nil, []}))
  end

  # the variable's value in every string of a repeated panel (its scoped variable)
  defp filled(p, name, value) do
    fill = fn whole, a, b, c -> if a <> b <> c == name, do: value, else: whole end
    walk(p, &Regex.replace(@ref, &1, fill))
  end

  defp walk(%{} = m, f), do: Map.new(m, fn {k, v} -> {k, walk(v, f)} end)
  defp walk(l, f) when is_list(l), do: Enum.map(l, &walk(&1, f))
  defp walk(s, f) when is_binary(s), do: f.(s)
  defp walk(v, _f), do: v

  # tile ids from the panels' ids: stable, so a preview's keys name the import's tiles
  defp keyed(items) do
    items
    |> Enum.with_index(1)
    |> Enum.map_reduce({MapSet.new(), %{}, nil}, fn {{p, original, n}, i},
                                                    {seen, firsts, section} ->
      base =
        if is_integer(p["id"]) and p["id"] in 0..999_999_999_999, do: "g#{p["id"]}", else: "n#{i}"

      key = unique(ket_id(p) || if(n > 0, do: "#{base}-#{n + 1}", else: base), seen)
      firsts = if n == 0, do: Map.put(firsts, original, key), else: firsts
      row? = p["type"] == "row"
      section = if row?, do: string(p["title"], "", 200), else: section

      {%{
         key: key,
         panel: p,
         original: original,
         copy_of: if(n > 0, do: firsts[original]),
         section: if(row?, do: nil, else: section)
       }, {MapSet.put(seen, key), firsts, section}}
    end)
    |> elem(0)
  end

  defp ket_id(%{"ket" => %{"tile" => %{"id" => id}}}) when is_binary(id),
    do: if(id =~ ~r/\A[A-Za-z0-9_-]{1,32}\z/, do: id)

  defp ket_id(_p), do: nil

  # the same for the preview and the import: `skip` names these keys. A tile id has at most 32 characters
  defp unique(key, seen) do
    if key in seen,
      do:
        2
        |> Stream.iterate(&(&1 + 1))
        |> Stream.map(&"#{String.slice(key, 0, 26)}-d#{&1}")
        |> Enum.find(&(&1 not in seen)),
      else: key
  end

  # ---- one panel ----

  defp planned(%{panel: p} = item, c) do
    r = p |> tile(c) |> saveable(p, item.key, c)
    title = string(p["title"], "", 200)

    tile =
      %{"id" => item.key, "title" => blank(title)}
      |> Map.merge(size(p))
      |> Map.merge(r.tile)
      |> then(&if r[:ket], do: Map.merge(&1, moved(p, r.tile, title)), else: &1)
      |> Map.reject(fn {_, v} -> v == nil end)

    Map.merge(item, %{
      panel_type: string(p["type"], "unknown", 100),
      title: if(title == "", do: tile["title"], else: title),
      status: r.status,
      notes: r[:notes] || [],
      construct: r[:construct],
      tile: tile,
      # Ket made this panel from its tile: it makes it again
      panel: if(r[:ket], do: nil, else: p)
    })
  end

  # a tile the project cannot save (an insight it does not have, a query that is none) stays as a note
  defp saveable(r, p, key, c) do
    case c.check.(r.tile |> Map.put("id", key) |> Map.reject(fn {_, v} -> v == nil end)) do
      :ok -> r
      {:error, e} -> note(p, e.message)
    end
  end

  # title and size as the panel has them now
  defp moved(p, t, title) do
    same = Export.size(t)
    pos = get(p, ["gridPos"])
    size = if pos["w"] == same["w"] and pos["h"] == same["h"], do: %{}, else: size(p)
    if title in ["", t["title"]], do: size, else: Map.put(size, "title", title)
  end

  defp size(%{"type" => "row"}), do: %{"w" => 12, "h" => 1}

  defp size(p) do
    pos = if is_map(p["gridPos"]), do: p["gridPos"], else: %{}

    %{
      "w" => (num(pos["w"], 12) / 2) |> round() |> max(1) |> min(12),
      "h" => (num(pos["h"], 8) * 3 / 8) |> round() |> max(1) |> min(8)
    }
  end

  defp tile(%{"ket" => %{"tile" => %{"type" => type} = t, "hash" => hash}} = p, c)
       when type in @tile_types do
    if hash == Export.signature(p),
      do: ket_tile(t),
      else: p |> Map.delete("ket") |> tile(c)
  end

  defp tile(%{"type" => "row"} = p, _c),
    do: %{
      tile: %{"type" => "text", "text" => "## " <> string(p["title"], "", 500), "title" => nil},
      status: "ok"
    }

  defp tile(%{"type" => "text"} = p, _c) do
    o = if is_map(p["options"]), do: p["options"], else: %{}
    text = (o["content"] || p["content"]) |> string("", 10_000) |> bytes(10_000)

    if (o["mode"] || p["mode"]) == "html",
      do: %{
        tile: %{"type" => "text", "text" => text},
        status: "approximate",
        notes: ["Ket shows markdown: the HTML may look different"]
      },
      else: %{tile: %{"type" => "text", "text" => text}, status: "ok"}
  end

  defp tile(p, c) do
    type = p["type"]

    if Map.has_key?(@modes, type) or type in ["logs", "traces"],
      do: queries(p, c),
      else: note(p, no_chart(p))
  end

  # the hash is no signature: whoever wrote the file chose the job, so its button always asks first
  defp ket_tile(%{"type" => "action", "action" => %{} = a} = t) do
    defaults =
      for %{"name" => name, "default" => v} <- maps(a["params"]),
          v not in [nil, ""],
          is_binary(name) do
        "#{name} = #{v |> Jason.encode!() |> String.slice(0, 80)}"
      end

    with_args = if defaults == [], do: "", else: " with #{Enum.join(defaults, ", ")}"

    %{
      ket: true,
      tile: Map.put(t, "action", Map.put(a, "confirm", true)),
      status: "approximate",
      notes: [
        "a button that runs the job #{string(a["job"], "?", 100)} of your script #{string(a["script"], "?", 100)}#{with_args}: " <>
          "it asks before each run. Leave it out if you do not trust this file"
      ]
    }
  end

  defp ket_tile(t), do: %{ket: true, tile: t, status: "ok"}

  defp no_chart(%{"libraryPanel" => %{}}),
    do:
      "a library panel's queries are not in the file: export it with Share, \"Export for sharing externally\""

  defp no_chart(p), do: "Ket has no #{string(p["type"], "unknown", 60)} chart"

  # what Ket cannot draw stays as a note; the export gives the panel back
  defp note(p, why) do
    title = string(p["title"], "", 200)

    %{
      tile: %{
        "type" => "text",
        "text" =>
          "**#{if title == "", do: string(p["type"], "Panel", 100), else: title}**\n\n#{why}."
      },
      status: "text",
      notes: [why]
    }
  end

  defp queries(p, c) do
    ts = for t <- maps(p["targets"]), t["hide"] != true, q = query(t, p, c), q != nil, do: q

    cond do
      ts == [] and is_map(p["libraryPanel"]) -> note(p, no_chart(p))
      ts == [] -> note(p, "the panel has no query")
      frame = Enum.find(ts, &match?({:frame, _}, &1)) -> insight(p, elem(frame, 1))
      Enum.all?(ts, &match?({:skip, _}, &1)) -> note(p, ts |> hd() |> elem(1))
      true -> checked(p, ts, c)
    end
  end

  # `{lang, query, legend}`, `{:frame, body}` (a panel over insights.frame), `{:skip, why}`, or nil for an empty one
  defp query(t, p, c) do
    ref = ref(t["datasource"]) || ref(p["datasource"])
    key = if ref in @internal, do: nil, else: ref
    s = c.sources[key || "default"] || %{mapping: guess(t) || "prometheus", name: key}

    case s.mapping do
      "ket" -> frame(t)
      "skip" -> {:skip, "its data source #{s.name} is not a Prometheus, Loki or Tempo"}
      kind -> kind |> text(t) |> asked(kind, t)
    end
  end

  defp asked({:error, why}, _kind, _t), do: {:skip, why}
  defp asked(q, _kind, _t) when q in [nil, ""], do: nil

  defp asked(q, kind, t),
    do: {@langs[kind], q, t["legendFormat"] |> string("", 1000) |> bytes(1000) |> blank()}

  defp text("tempo", %{"queryType" => "traceqlSearch"} = t), do: search(t)

  defp text("tempo", %{"queryType" => q})
       when q in ["serviceMap", "nativeSearch", "search", "upload"],
       do: {:error, "Ket has no Tempo #{q} query"}

  defp text("tempo", t), do: trimmed(t["query"])
  defp text(_kind, t), do: trimmed(t["expr"] || t["query"])

  defp trimmed(q) when is_binary(q), do: String.trim(q)
  defp trimmed(_), do: nil

  # Tempo's search form as TraceQL: `{scope.tag op "value" && ...}`
  defp search(t) do
    conds =
      for %{"tag" => tag} = f <- maps(t["filters"]),
          is_binary(tag),
          values = f["value"] |> List.wrap() |> Enum.filter(&scalar?/1) |> Enum.map(&to_string/1),
          values not in [[], [""]] do
        quoted? = f["valueType"] not in ["int", "float", "duration", "keyword", "boolean"]
        lit = Enum.join(values, "|")
        op = if length(values) > 1, do: "=~", else: string(f["operator"], "=", 2)

        "#{scope(f["scope"])}#{tag} #{op} #{if quoted? or length(values) > 1, do: inspect(lit), else: lit}"
      end

    "{ #{Enum.join(conds, " && ")} }"
  end

  defp scalar?(v), do: is_binary(v) or is_number(v) or is_boolean(v)

  defp scope(s) when s in ["resource", "span"], do: s <> "."
  defp scope("intrinsic"), do: ""
  defp scope(_), do: "."

  defp checked(p, ts, c) do
    vars = Map.new(c.vars, fn {k, v} -> {k, v.value} end)
    {asked, left} = Enum.split_with(ts, &match?({lang, _, _} when is_binary(lang), &1))

    results = Enum.map(asked, fn {lang, q, _} = t -> {t, Tiles.check(lang, q, vars)} end)
    good = for {t, {:ok, kind}} <- results, do: {t, kind}
    failed = for {t, {:error, e}} <- results, do: {t, e}

    notes =
      Enum.map(left, fn {:skip, why} -> why end) ++
        Enum.map(failed, fn {{_, q, _}, e} -> "left out #{short(q)}: #{e.message}" end) ++
        display_notes(p)

    if good == [], do: unsupported(failed, results), else: shown(p, good, Enum.uniq(notes))
  end

  defp short(q), do: "`#{if String.length(q) > 80, do: String.slice(q, 0, 80) <> "…", else: q}`"

  defp unsupported([{{lang, q, _}, e} | _], _results) do
    construct = e.details[:unsupported] || e.details["unsupported"]
    construct = if construct, do: String.trim(to_string(construct), "`")
    tile = %{"promql" => "metric", "logql" => "log_volume", "traceql" => "trace_stats"}[lang]

    config =
      %{
        "reason" => e.message,
        "construct" => construct,
        "language" => lang,
        "query" => bytes(q, 8000),
        "tile" => tile
      }
      |> Map.reject(fn {_, v} -> v == nil end)

    %{
      tile: %{"type" => "unsupported", "config" => config},
      status: "unsupported",
      construct: construct,
      notes: [e.message]
    }
  end

  # numbers go in one chart; lines or traces only when nothing in the panel is a number
  defp shown(p, good, notes) do
    series = for {t, :series} <- good, do: t

    {tile, used} =
      if series == [], do: listed(p, hd(good)), else: {charted(p, series), length(series)}

    notes = notes ++ left_out(length(good) - min(used, @max_queries))
    %{tile: tile, status: if(notes == [], do: "ok", else: "approximate"), notes: notes}
  end

  defp left_out(0), do: []
  defp left_out(1), do: ["1 more query is left out"]
  defp left_out(n), do: ["#{n} more queries are left out"]

  defp listed(p, {{_lang, q, _legend}, :logs}),
    do: {%{"type" => "log_stream", "config" => limited(%{"logql" => q}, p, 500)}, 1}

  defp listed(p, {{_lang, q, _legend}, _traces}),
    do: {%{"type" => "trace_list", "config" => limited(%{"traceql" => q}, p, 100)}, 1}

  @charts %{"promql" => "metric", "logql" => "log_volume", "traceql" => "trace_stats"}

  defp charted(p, [{lang, q, legend}]),
    do: %{
      "type" => @charts[lang],
      "config" => compact(%{lang => q, "legend" => legend}),
      "viz" => viz(p)
    }

  defp charted(p, many) do
    qs =
      for {lang, q, l} <- Enum.take(many, @max_queries),
          do: compact(%{"lang" => lang, "query" => q, "legend" => l})

    %{"type" => "metric", "config" => %{"queries" => qs}, "viz" => viz(p)}
  end

  defp limited(config, p, max) do
    case Enum.find_value(maps(p["targets"]), &(&1["maxLines"] || &1["limit"])) do
      n when is_integer(n) and n > 0 -> Map.put(config, "limit", min(n, max))
      _ -> config
    end
  end

  defp display_notes(p) do
    fc = if is_map(p["fieldConfig"]), do: p["fieldConfig"], else: %{}
    defaults = if is_map(fc["defaults"]), do: fc["defaults"], else: %{}

    List.wrap(@drawn[p["type"]]) ++
      if(maps(p["transformations"]) != [], do: ["its transformations are not applied"], else: []) ++
      if(Enum.any?(maps(defaults["mappings"]), &(&1["type"] != "special")),
        do: ["its value mappings are not applied"],
        else: []
      ) ++
      if(maps(fc["overrides"]) != [], do: ["its field overrides are not applied"], else: []) ++
      if(is_binary(p["timeFrom"]) and p["timeFrom"] != "",
        do: ["it follows the dashboard's range, not its own"],
        else: []
      )
  end

  # how the tile draws: mode, unit, decimals, bounds and thresholds of the field defaults (or the old graph's axes)
  defp viz(p) do
    d = get(p, ["fieldConfig", "defaults"])
    custom = if is_map(d["custom"]), do: d["custom"], else: %{}
    axis = p["yaxes"] |> maps() |> List.first() || %{}
    mode = @modes[p["type"]] || "line"

    %{
      "mode" => if(mode == "line", do: line_mode(p, custom), else: mode),
      "unit" => blank(string(d["unit"] || axis["format"] || p["format"], nil, 64)),
      "decimals" => decimals(d["decimals"]),
      "min" => number(d["min"]),
      "max" => number(d["max"]),
      "thresholds" => thresholds(d, mode, custom),
      "calc" => if(mode == "value", do: calc(p))
    }
    |> compact()
  end

  defp calc(p) do
    calcs = p |> get(["options", "reduceOptions"]) |> Map.get("calcs") |> List.wrap()
    @calcs[List.first(calcs) || p["valueName"]]
  end

  defp compact(m), do: Map.reject(m, fn {_, v} -> v == nil end)

  defp decimals(n) when is_integer(n) and n in 0..10, do: n
  defp decimals(_), do: nil

  defp line_mode(p, custom) do
    cond do
      p["stack"] == true or get(custom, ["stacking"])["mode"] in ["normal", "percent"] ->
        "stacked"

      p["bars"] == true or custom["drawStyle"] == "bars" ->
        "bar"

      num(custom["fillOpacity"], 0) >= 15 ->
        "area"

      true ->
        "line"
    end
  end

  defp thresholds(d, mode, custom) do
    steps = d |> get(["thresholds"]) |> Map.get("steps") |> maps() |> Enum.take(20)

    drawn? =
      mode in ["value", "table"] or get(custom, ["thresholdsStyle"])["mode"] not in [nil, "off"]

    if drawn? and get(d, ["thresholds"])["mode"] != "percentage" and length(steps) > 1,
      do:
        for(
          s <- steps,
          do: %{"color" => string(s["color"], "green", 64), "value" => number(s["value"])}
        )
  end

  # --- insights

  # a panel over `insights.frame` (Ket's example dashboards and exports) is that insight
  defp frame(%{"frame" => %{} = body}), do: {:frame, body}

  defp frame(t) do
    url = string(t["url"], "", 2000)
    data = get(t, ["url_options"])["data"]

    with true <- url =~ ~r{/insights/frame/?\z} and is_binary(data),
         # Grafana's built-ins stand unquoted in the body
         {:ok, %{} = body} <- ~r/\$\{?__\w+\}?/ |> Regex.replace(data, "0") |> Jason.decode() do
      {:frame, body}
    else
      _ -> {:skip, "Ket reads JSON panels only when they call insights.frame"}
    end
  end

  defp insight(p, body) do
    stat? = @modes[p["type"]] == "value"

    if(is_binary(body["insight_id"]) and body["insight_id"] =~ ~r/\Ains_/,
      do:
        {:ok,
         %{"type" => if(stat?, do: "stat", else: "insight"), "insight_id" => body["insight_id"]}},
      else: inline(body)
    )
    |> case do
      {:ok, tile} -> %{tile: tile, status: "ok"}
      {:error, why} -> note(p, why)
    end
  end

  defp inline(%{"ast" => %{} = ast}), do: {:ok, %{"type" => "query", "query" => ast}}

  defp inline(%{"ketql" => q}) when is_binary(q),
    do:
      {:ok,
       %{"type" => "query", "query" => %{"kind" => "sql", "dialect" => "ketql", "query" => q}}}

  defp inline(%{"sql" => %{"query" => q} = s}) when is_binary(q),
    do:
      {:ok,
       %{
         "type" => "query",
         "query" => %{"kind" => "sql", "dialect" => s["dialect"] || "ketql", "query" => q}
       }}

  defp inline(_),
    do: {:error, "the panel names its insight by a variable: add that insight as a tile"}

  # ---- data sources ----

  defp sources(d, panels, mapping) do
    names = ds_names(d)

    d
    |> ds_uses(panels)
    |> Enum.group_by(fn {ref, _} -> ref(ref) || "default" end)
    |> Map.drop(@internal)
    |> Map.new(fn {key, uses} -> {key, source(key, uses, names[key], panels, mapping[key])} end)
  end

  # `{reference, target or variable}` of everything that asks a data source
  defp ds_uses(d, panels) do
    asked = Enum.filter(panels, &(maps(&1["targets"]) != []))
    vars = maps(get(d, ["templating"])["list"])

    for(p <- asked, t <- [p | maps(p["targets"])], ref = t["datasource"], do: {ref, t}) ++
      for(v <- vars, ref = v["datasource"], do: {ref, v}) ++
      for(
        %{"targets" => ts} = p <- asked,
        p["datasource"] == nil,
        t <- maps(ts),
        t["datasource"] == nil,
        do: {nil, t}
      )
  end

  defp source(key, uses, named, panels, asked) do
    {name, type} = named || {if(key == "default", do: "Default data source", else: key), nil}
    type = type || Enum.find_value(uses, fn {ref, _} -> ref_type(ref) end)

    %{
      key: key,
      name: name,
      type: type,
      panels: Enum.count(panels, &asks?(&1, key)),
      mapping: if(asked in mappings(), do: asked, else: kind(type, uses))
    }
  end

  defp ref_type(%{"type" => type}), do: blank(string(type, nil, 100))
  defp ref_type(_), do: nil

  defp kind(nil, uses), do: Enum.find_value(uses, "prometheus", fn {_, t} -> guess(t) end)
  defp kind(type, _uses), do: @ds_kinds[type] || "skip"

  defp asks?(p, key),
    do: Enum.any?([p | maps(p["targets"])], &((ref(&1["datasource"]) || "default") == key))

  # the data sources the file asks for (`__inputs`) and its data source variables: `%{key => {label, plugin}}`
  defp ds_names(d) do
    inputs =
      for %{"type" => "datasource", "name" => n} = i <- maps(d["__inputs"]),
          do: {n, {string(i["label"], n, 100), i["pluginId"]}}

    vars =
      for %{"type" => "datasource", "name" => n} = v <- maps(get(d, ["templating"])["list"]),
          is_binary(v["query"]),
          do: {n, {string(v["label"], n, 100), v["query"]}}

    Map.new(inputs ++ vars)
  end

  # `{type, uid}`, a name (before Grafana 8.3) or a reference to an input or variable
  defp ref(%{"uid" => uid}) when is_binary(uid) and uid != "", do: ref(uid)
  defp ref(%{"type" => type}) when is_binary(type), do: type

  defp ref("$" <> _ = s),
    do: s |> String.trim_leading("$") |> String.trim_leading("{") |> String.trim_trailing("}")

  defp ref(s) when is_binary(s) and s != "", do: String.slice(s, 0, 200)
  defp ref(_), do: nil

  # a target without a typed data source, by its shape
  defp guess(%{"expr" => e}) when is_binary(e),
    do: if(e =~ ~r/\A\s*\{|\|[=~]|\}\s*\|/, do: "loki", else: "prometheus")

  defp guess(%{"queryType" => "traceql" <> _}), do: "tempo"
  defp guess(%{"url" => u}) when is_binary(u), do: "ket"
  defp guess(_), do: nil

  # ---- variables ----

  # `%{name => %{value, source, values}}` in order of the file (a later one's query may name an earlier one)
  defp variables(d, sources, list) do
    d
    |> get(["templating"])
    |> Map.get("list")
    |> maps()
    |> Enum.filter(&(is_binary(&1["name"]) and &1["name"] =~ ~r/\A\w{1,64}\z/))
    |> Enum.take(@max_params)
    |> Enum.reduce({%{}, []}, fn v, {vars, warnings} ->
      case variable(v, vars, sources, list) do
        nil -> {vars, warnings}
        {:drop, why} -> {vars, warnings ++ [why]}
        {var, more} -> {Map.put(vars, v["name"], var), warnings ++ more}
      end
    end)
  end

  defp variable(%{"type" => "datasource"}, _vars, _sources, _list), do: nil

  defp variable(%{"type" => "constant"} = v, _vars, _sources, _list),
    do: {%{value: string(v["query"], "", 4000), source: nil, values: []}, []}

  defp variable(%{"type" => "textbox"} = v, _vars, _sources, _list) do
    value = blank(current(v)) || string(v["query"], "", 4000)
    # `.*` is how a Ket export writes "every value"
    {%{value: if(value == ".*", do: "", else: value), source: nil, values: []}, []}
  end

  defp variable(%{"type" => type} = v, _vars, _sources, _list)
       when type in ["custom", "interval"] do
    options =
      for(
        o <- string(v["query"], "", 16_000) |> String.split(~r/(?<!\\),/),
        do: o |> String.split(" : ") |> List.last() |> String.trim()
      )
      |> Enum.reject(&(&1 in ["", "auto"] or byte_size(&1) > 256))
      |> Enum.uniq()
      |> Enum.take(200)

    picked(v, %{"kind" => "options", "options" => options}, options, [])
  end

  defp variable(%{"type" => "query"} = v, vars, sources, list) do
    kind = sources[ref(v["datasource"]) || "default"][:mapping] || "prometheus"

    regex =
      if v["regex"] in [nil, ""],
        do: [],
        else: ["$#{v["name"]} lists every value: its regex filter is not applied"]

    case label_values(kind, v["query"]) do
      {k, q, label} ->
        source =
          compact(%{"kind" => k, "query" => blank(q), "label" => label})

        filled = Map.new(vars, fn {n, x} -> {n, x.value} end)
        lang = if k == "loki_label", do: "logql", else: "promql"
        values = list.(k, Tiles.fill_text(lang, q || "", filled), label)
        picked(v, source, values, regex)

      nil ->
        {%{value: current(v), source: nil, values: []},
         ["$#{v["name"]} is free text: Ket lists values of label_values() queries only"]}
    end
  end

  defp variable(v, _vars, _sources, _list),
    do:
      {:drop,
       "$#{v["name"]} is left out: Ket has no #{string(v["type"], "unknown", 40)} variables"}

  defp picked(v, source, values, warnings) do
    multi? = v["multi"] == true

    source =
      source |> Map.put("multi", multi?) |> Map.put("title", blank(string(v["label"], nil, 64)))

    value = current(v)
    # Grafana starts on the first value where "All" is no choice
    value =
      if value == "" and v["includeAll"] != true and not multi?,
        do: List.first(values) || "",
        else: value

    all =
      if v["includeAll"] == true and v["allValue"] not in [nil, "", ".*", ".+"],
        do: ["$#{v["name"]}: All means every value in Ket, not #{inspect(v["allValue"])}"],
        else: []

    {%{value: value, source: Map.reject(source, fn {_, x} -> x == nil end), values: values},
     warnings ++ all}
  end

  defp current(v) do
    case get(v, ["current"])["value"] do
      all when all in ["$__all", ["$__all"], "$__auto", nil] ->
        ""

      "$__auto" <> _ ->
        ""

      l when is_list(l) ->
        l |> Enum.filter(&is_binary/1) |> Enum.join("|") |> String.slice(0, 4000)

      s when is_binary(s) ->
        String.slice(s, 0, 4000)

      n when is_number(n) ->
        to_string(n)

      _ ->
        ""
    end
  end

  # Prometheus' `label_values(selector, label)` and Loki's `{label, stream}`
  defp label_values("loki", %{"label" => l} = q) when is_binary(l) and l != "",
    do: {"loki_label", string(q["stream"], nil, 4000), l}

  defp label_values(kind, %{"query" => q}), do: label_values(kind, q)

  defp label_values(kind, q) when is_binary(q) and kind in ["prometheus", "loki"] do
    k = if kind == "loki", do: "loki_label", else: "prom_label"

    case Regex.run(~r/\A\s*label_values\(\s*(?:(.+),)?\s*([A-Za-z_]\w*)\s*\)\s*\z/s, q) do
      [_, sel, label] -> {k, sel |> String.trim() |> String.slice(0, 4000) |> blank(), label}
      _ -> nil
    end
  end

  defp label_values(_kind, _q), do: nil

  defp dashboard_variables(d, vars, ket) do
    saved = if is_map(ket["variables"]), do: ket["variables"], else: %{}
    # a Ket export's params come back as they were while Grafana still has their variables
    values = Map.new(vars, fn {k, v} -> {k, v.value} end)
    known = Map.take(get(saved, ["params"]), Map.keys(vars))
    params = values |> Map.merge(known) |> Map.delete("ket_url")

    saved
    |> Map.take(~w(range date_from date_to interval filters))
    |> then(&if &1 == %{}, do: %{"range" => range(d)}, else: &1)
    |> Map.merge(%{"params" => params, "param_sources" => param_sources(d, vars, saved)})
    |> Map.reject(fn {_, v} -> v in [nil, %{}] end)
  end

  defp param_sources(d, vars, saved) do
    names = Enum.map(maps(get(d, ["templating"])["list"]), & &1["name"])
    sources = for {k, %{source: s}} <- vars, s != nil, into: %{}, do: {k, s}

    sources
    |> Map.merge(Map.take(get(saved, ["param_sources"]), names))
    |> Enum.take(20)
    |> Map.new()
  end

  # Ket's nearest range that covers Grafana's
  defp range(d) do
    with from when is_binary(from) <- get(d, ["time"])["from"],
         [_, n, u] <- Regex.run(~r/\Anow-(\d{1,6})([smhdwMy])/, from) do
      s = String.to_integer(n) * @units_s[u]
      @ranges |> Enum.find({"90d", 0}, fn {_, max} -> s <= max end) |> elem(0)
    else
      _ -> "24h"
    end
  end

  # ---- warnings ----

  defp too_many(d) do
    n = d["panels"] |> maps() |> Enum.map(&(1 + length(maps(&1["panels"])))) |> Enum.sum()
    if n > @max_panels, do: ["only the first #{@max_panels} of #{n} panels are read"], else: []
  end

  defp repeat_warnings(panels, c) do
    for %{"repeat" => name} = p <- panels, is_binary(name) and name != "", values(p, c) == [] do
      "\"#{string(p["title"], "a panel", 100)}\" repeats per $#{name}, which has no values in this environment: it is made once"
    end
    |> Enum.uniq()
  end

  defp annotation_warning(d) do
    if d |> get(["annotations"]) |> Map.get("list") |> maps() |> Enum.any?(&(&1["builtIn"] != 1)),
      do: [
        "Grafana's annotation queries are kept for the export, not shown: Ket draws its own annotations"
      ],
      else: []
  end

  # ---- untrusted values ----

  defp maps(l) when is_list(l), do: Enum.filter(l, &is_map/1)
  defp maps(_), do: []

  defp get(m, path),
    do: Enum.reduce(path, m, fn k, m -> if is_map(m) and is_map(m[k]), do: m[k], else: %{} end)

  defp string(s, _default, max) when is_binary(s), do: String.slice(s, 0, max)
  defp string(_s, default, _max), do: default

  # at most `max` bytes, cut on a character
  defp bytes(s, max), do: if(byte_size(s) <= max, do: s, else: String.slice(s, 0, div(max, 4)))

  defp num(n, _default) when is_number(n), do: n
  defp num(_n, default), do: default

  defp number(n) when is_number(n), do: n
  defp number(_), do: nil

  defp blank(s) when s in [nil, ""], do: nil
  defp blank(s), do: s

  defp bad(msg), do: {:error, Error.new(:invalid_input, msg)}
end
