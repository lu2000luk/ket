defmodule Ket.Ops.Dashboards.Export do
  @moduledoc """
  Op `dashboards.export` (15 §6.1, §6.6, §6.7; #289): a dashboard or a view as one file, always in the background.

  The call checks and freezes what the file holds: the tiles the caller may read (the others are listed as hidden,
  by title, on the cover and in the Query sheet), the variables, the caller's PII masking, the clock (relative
  ranges are as of the call). It queues an ad-hoc export row (`exr_`, source `dashboard_file`, kept 7 days,
  `export.succeeded` / `export.failed` webhooks); `wait: true` writes the file within the call instead (scripts,
  whose bridge call waits for it). One `read:dashboards.export` audit row per call.

  Tiles in the file, in grid order: insight, stat, view and query tiles run as `insights.export` runs them (the
  shared shaper, masked breakdowns, at most 100 000 rows each); widget tiles as their catalog calls, each the first
  list of rows its first call returns; text tiles as text; action tiles are left out.

    * `xlsx`: a sheet per tile with data, named by its title (31 characters, unique), plus Query.
    * `svg`: the whole grid as one image (`Ket.Exports.Grid`) under a cover header, at most 16 384 px tall.
    * `png`, `pdf`: shortcut: `unavailable` until the render worker has its PNG and PDF steps (plan 15 §6.3 as
      built); `Ket.Exports.Grid.pages/3` already cuts the grid into pages for the PDF.
  """

  alias Ket.{Actor, Error, Pipelines, Storage}
  alias Ket.Exports.{Grid, Xlsx}
  alias Ket.Insights.Saved
  alias Ket.Ops.Dashboards.{Run, Runner, ViewShape}
  alias Ket.Ops.Insights.Export, as: InsightExport
  alias OpenApiSpex.Schema

  @types %{
    "xlsx" => "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
    "svg" => "image/svg+xml",
    "png" => "image/png",
    "pdf" => "application/pdf"
  }
  @not_built ~w(png pdf)
  @max_px 16_384
  @width 1200
  @inline_max 8 * 1024 * 1024
  # rows kept per tile, so a 50-tile file stays bounded in memory (insights.export alone keeps 100 000); an image
  # draws at most 16 384 / 18 px lines of a table
  @max_rows 10_000
  @svg_rows 1_000

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DashboardsExportInput",
      type: :object,
      properties: %{
        env_id: %Schema{
          type: :string,
          description: "Environment id (`env_...`): where the tiles run"
        },
        id: %Schema{
          type: :string,
          maxLength: 64,
          description: "a `dsh_` dashboard id, or a view key (`overview`, `web`, `ai`, ...)"
        },
        format: %Schema{type: :string, enum: ["pdf", "png", "xlsx", "svg"]},
        variables: %Schema{
          type: :object,
          additionalProperties: true,
          description:
            "over the saved variables: range (\"7d\"), date_from/date_to, interval, filters, params"
        },
        theme: %Schema{type: :string, enum: ["light", "dark"]},
        locale: %Schema{type: :string, maxLength: 35},
        timezone: %Schema{type: :string, maxLength: 64, description: "IANA zone"},
        paper: %Schema{type: :string, enum: ["a4", "letter"]},
        orientation: %Schema{type: :string, enum: ["portrait", "landscape"]},
        appendix: %Schema{
          type: :boolean,
          description: "PDF: a table of every tile after the grid"
        },
        title: %Schema{type: :string, maxLength: 200},
        wait: %Schema{
          type: :boolean,
          description: "write the file within this call (returns status done)"
        },
        inline: %Schema{
          type: :boolean,
          description: "with wait: also return the file as content_base64 (≤ 8 MiB)"
        }
      },
      required: [:env_id, :id, :format],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DashboardsExportOutput",
      type: :object,
      properties: %{
        status: %Schema{type: :string, enum: ["running", "done", "failed"]},
        export_id: %Schema{
          type: :string,
          description: "`exr_` id (exports.get_adhoc, exports.download)"
        },
        name: %Schema{type: :string},
        content_type: %Schema{type: :string},
        tiles: %Schema{type: :integer, description: "tiles in the file"},
        hidden: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "titles of the tiles left out because the caller may not read them"
        },
        bytes: %Schema{type: :integer, nullable: true},
        url: %Schema{type: :string, description: "with wait: signed download link, 24 h"},
        expires_at: %Schema{type: :string, format: :"date-time"},
        error: %Schema{type: :string, description: "why a waited export failed"},
        content_base64: %Schema{
          type: :string,
          description: "the file, with wait and inline (≤ 8 MiB)"
        }
      },
      required: [:status, :export_id, :name, :content_type, :tiles, :hidden]
    })
  end

  use Ket.Op,
    name: "dashboards.export",
    summary: "Export a dashboard as a file",
    description: """
    Exports a dashboard (`id`: dsh_ id) or a view (`id`: a view key such as overview or web) in this environment
    as `format` xlsx (a sheet per tile with data, named by its title, plus a Query sheet) or svg (the whole grid
    as one image under a header, at most 16384 px tall). pdf and png are not available on this server yet.
    `variables` override the saved ones; tiles the caller may not read are left out and named in `hidden`.
    Always runs in the background: returns {status: running, export_id}; poll exports.get_adhoc or wait for the
    export.succeeded webhook, then exports.download. `wait: true` writes the file within the call and returns
    its signed `url` (`inline: true`: also `content_base64`, ≤ 8 MiB).
    """,
    permission: "insights:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/dashboards/:id/export"},
    risk: :read,
    toolset: :insights,
    audit_read: true,
    pii_output: true,
    long_running: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "dsh_01h455vb4pex5vsknk084sn02q",
          format: "xlsx"
        },
        output: %{
          status: "running",
          export_id: "exr_01h455vb4pex5vsknk084sn02r",
          name: "Growth.xlsx",
          content_type: "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
          tiles: 12,
          hidden: ["AI spend"]
        },
        note:
          "a dashboard as XLSX in the background; one tile needs a permission the caller lacks"
      },
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "overview",
          format: "svg",
          variables: %{"range" => "30d"},
          wait: true
        },
        output: %{
          status: "done",
          export_id: "exr_01h455vb4pex5vsknk084sn02r",
          name: "Overview.svg",
          content_type: "image/svg+xml",
          tiles: 9,
          hidden: [],
          bytes: 48_210,
          url: "https://ket.example.com/api/v1/objects/eyJrIjoi.c2ln",
          expires_at: "2026-03-02T10:00:05.000Z"
        },
        note: "the Overview over the last 30 days as one image, written within the call"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]

    with {:ok, src} <- Run.source(actor, input.id, t),
         :ok <- check(input),
         {shown, hidden} = Enum.split_with(src.tiles, ViewShape.visibility(actor, t)),
         shown = Enum.reject(shown, &(&1["type"] == "action")),
         :ok <- fits(input.format, shown, hidden),
         spec = spec(src, shown, hidden, input, opts),
         {:ok, x} <-
           Pipelines.create_adhoc(t, actor, %{
             source: spec,
             format: input.format,
             filename: filename(spec["options"]["title"]),
             queue: input.wait != true
           }) do
      out = %{
        status: "running",
        export_id: x.id,
        name: x.filename,
        content_type: @types[input.format],
        tiles: length(shown),
        hidden: spec["hidden"]
      }

      out = if input.wait, do: wait(t, x, out, input.inline == true), else: out
      {:ok, out, changes(src, input.format, actor, out)}
    end
  end

  # what the file holds, frozen now: the visible tiles, the variables, the caller's masking and the clock
  defp spec(src, shown, hidden, input, opts) do
    t = opts[:target]

    %{
      "kind" => "dashboard_file",
      "dashboard" => %{"id" => src.id, "view_key" => src.view_key, "name" => src.name},
      "tiles" => shown,
      "hidden" => Enum.map(hidden, &tile_title(&1, t)),
      "variables" => Map.merge(src.variables || %{}, json(input.variables || %{})),
      "mask" => opts[:mask_pii] && Enum.sort(MapSet.to_list(opts[:mask_pii])),
      "now" => DateTime.to_iso8601(DateTime.utc_now()),
      "options" =>
        drop_nil(%{
          "title" => input.title || src.name,
          "theme" => input.theme || "light",
          "locale" => input.locale || "en-US",
          "timezone" => input.timezone,
          "paper" => input.paper,
          "orientation" => input.orientation,
          "appendix" => input.appendix == true
        })
    }
  end

  defp check(input) do
    cond do
      input.format in @not_built ->
        {:error,
         Error.new(
           :unavailable,
           "#{input.format} exports need the render worker's image step, which this server does not have yet: use xlsx or svg"
         )}

      input.timezone &&
          not match?({:ok, _}, DateTime.shift_zone(DateTime.utc_now(), input.timezone)) ->
        invalid("timezone: unknown IANA zone #{input.timezone}")

      input.inline == true and input.wait != true ->
        invalid("inline needs wait: true")

      true ->
        :ok
    end
  end

  # the whole grid as one image: at most 16 384 px tall, else a PDF
  defp fits("svg", shown, hidden) do
    h = Grid.cover_px(hidden) + Grid.rows_px(Grid.rows(Grid.place(shown))) + 16

    if h <= @max_px,
      do: :ok,
      else:
        invalid(
          "the dashboard is #{h} px tall, over the #{@max_px} px of one image: export it as pdf or xlsx"
        )
  end

  defp fits(_format, _shown, _hidden), do: :ok

  # `wait`: the job's work now, in this process; no job was queued, so nothing else writes (and deletes) the file.
  # shortcut: one attempt, a failure is final; a node crash mid-write leaves the row running (queue a job if it bites)
  defp wait(t, x, out, inline?) do
    _ = Pipelines.perform_adhoc(x.id, 1, 1)

    case Pipelines.get_adhoc(t, x.id) do
      {:ok, %{status: :succeeded} = x} ->
        {:ok, link} = Pipelines.adhoc_download(t, x.id)

        out =
          Map.merge(out, %{
            status: "done",
            bytes: x.bytes,
            url: link.url,
            expires_at: link.expires_at
          })

        with true <- inline? and x.bytes <= @inline_max,
             {:ok, body} <- Storage.get(x.storage_key) do
          Map.put(out, :content_base64, Base.encode64(body))
        else
          _ -> out
        end

      {:ok, x} ->
        Map.merge(out, %{status: "failed", error: x.error || "the export failed"})
    end
  end

  defp changes(src, format, actor, out) do
    %{
      format: [nil, format],
      source: [nil, %{dashboard_id: src.id, view_key: src.view_key}],
      export_id: [nil, out.export_id],
      tiles: [nil, out.tiles],
      hidden: [nil, length(out.hidden)],
      bytes: [nil, out[:bytes]],
      outcome: [nil, out.status],
      surface: [nil, to_string(actor.via || actor.kind)]
    }
  end

  # ---- the file (the ad-hoc export job) ----

  @doc false
  # one attempt of an async export (`Ket.Pipelines` calls it for `dashboard_file` rows), as `system` with the
  # caller's masking; the tiles and variables are the ones the call froze
  def write_file(%{source: spec} = x) do
    case write(spec, x) do
      {:ok, _} = ok -> ok
      {:error, %Error{message: m}} -> {:error, m}
      {:error, m} when is_binary(m) -> {:error, m}
      {:error, _} -> {:error, "could not write the export file"}
    end
  end

  defp write(spec, x) do
    conf = Application.get_env(:ket, Ket.Pipelines, [])
    actor = %Actor{kind: :system, id: "system", request_id: x.id}
    format = Atom.to_string(x.format)

    with {:ok, t} <- Ket.Ops.resolve(:environment, %{env_id: x.env_id}),
         opts =
           [target: t] ++
             if(conf[:read_conn], do: [conn: conf[:read_conn]], else: []) ++
             Keyword.take(conf, [:admin_conn]),
         blocks = blocks(actor, spec, opts, format),
         {:ok, body} <- encode(format, spec, blocks, t),
         key = Storage.key(x, "exports", x.id, format, x.inserted_at),
         {:ok, bytes} <- put(key, body) do
      {:ok, %{rows: row_count(blocks), bytes: bytes, key: key}}
    end
  end

  defp row_count(blocks),
    do: Enum.sum(for %{data: {:table, _, rows, _}} <- blocks, do: length(rows))

  defp put(key, body) do
    case Storage.put(key, body) do
      {:ok, _} = ok -> ok
      {:error, _} -> {:error, "could not write the export file"}
    end
  end

  # each tile's title, placement and data (`{:table, cols, rows, truncated}`, `{:text, md}`, `{:error, message}`
  # or nil) and, for an image, its chart
  defp blocks(actor, spec, opts, format) do
    t = opts[:target]
    {:ok, now, _} = DateTime.from_iso8601(spec["now"])
    vars = spec["variables"] || %{}

    spec["tiles"]
    |> Grid.place()
    |> Enum.map(fn p ->
      tile = p.tile
      size = Grid.body_size(p, @width)

      {data, chart} =
        try do
          tile_data(actor, tile, spec, {vars, now, size, format}, opts)
        rescue
          e -> {{:error, "the tile failed: #{inspect(e.__struct__)}"}, nil}
        end

      %{placement: p, title: tile_title(tile, t), data: data, chart: chart}
    end)
  end

  defp tile_data(_actor, %{"type" => "text"} = tile, _spec, _ctx, _opts),
    do: {{:text, tile["text"] || ""}, nil}

  defp tile_data(actor, %{"type" => "widget"} = tile, spec, {vars, now, _size, _f}, opts) do
    t = opts[:target]

    case Runner.tile_calls(tile, vars, t, now) do
      {:ok, [{op, input} | _]} -> {widget(op, input, spec["mask"], actor), nil}
      _ -> {nil, nil}
    end
  end

  defp tile_data(actor, tile, spec, {vars, now, size, format}, opts) do
    t = opts[:target]

    with {:ok, [call | _]} <- Runner.tile_calls(tile, vars, t, now),
         {:ok, src} <- source(call, tile, t),
         ispec = insight_spec(src, spec, size),
         {:ok, result} <- InsightExport.result(actor, ispec, opts),
         {:ok, {cols, rows, truncated}} <- InsightExport.rows(ispec, result) do
      {rows, more} = Enum.split(rows, if(format == "svg", do: @svg_rows, else: @max_rows))

      chart =
        with "svg" <- format,
             {:ok, svg} <- InsightExport.chart(ispec, result) do
          svg
        else
          _ -> nil
        end

      {{:table, cols, rows, truncated or more != []}, chart}
    else
      {:ok, []} -> {nil, nil}
      {:error, %Error{message: m}} -> {{:error, m}, nil}
      _ -> {{:error, "the tile could not run"}, nil}
    end
  end

  # the tile's Op call (as `dashboards.run` plans it) as an `insights.export` source
  defp source({"insights.query", input}, tile, _t),
    do: {:ok, %{"type" => "ast", "query" => Map.delete(input, "env_id"), "viz" => tile["viz"]}}

  defp source({"insights.run", input}, tile, t) do
    with {:ok, i} <- Saved.get(t.project_id, input["id"]),
         {:ok, src} <-
           InsightExport.saved(i, %{params: input["params"], variables: input["variables"]}) do
      {:ok, if(tile["viz"], do: Map.put(src, "viz", tile["viz"]), else: src)}
    end
  end

  defp source({"sql.query", input}, tile, _t),
    do:
      {:ok,
       %{
         "type" => "sql",
         "viz" => tile["viz"],
         "query" => Map.take(input, ["query", "dialect", "params", "variables"])
       }}

  defp insight_spec(src, spec, {w, h}) do
    o = spec["options"]

    %{
      "source" => src,
      "format" => "json",
      "mask" => spec["mask"],
      "options" =>
        drop_nil(%{
          "theme" => o["theme"],
          "locale" => o["locale"],
          "timezone" => o["timezone"],
          "width" => w,
          "height" => h,
          "scale" => 1,
          "shape" => "wide",
          "include" => %{}
        })
    }
  end

  # a widget's first call, run as the system with the caller's masking (the call's own permission was the
  # caller's when the tile passed the visibility check), its first list of rows as a table
  defp widget(op_name, input, mask, actor) do
    with {:ok, op} <- fetch(op_name),
         {:ok, cast} <- Ket.Ops.cast_input(op, input),
         {:ok, target} <- Ket.Ops.resolve(op.scope, cast),
         mask = if(op.pii_output && mask, do: MapSet.new(mask)),
         {:ok, result} <- call(op, actor, cast, target, mask) do
      table(result)
    else
      {:error, %Error{message: m}} -> {:error, m}
      _ -> {:error, "the widget could not run"}
    end
  end

  defp fetch(name) do
    case Ket.Ops.fetch(name) do
      {:ok, op} -> {:ok, op}
      :error -> {:error, Error.new(:not_found, "unknown op #{name}")}
    end
  end

  defp call(op, actor, cast, target, mask) do
    case op.module.run(actor, cast, target: target, mask_pii: mask) do
      {:ok, r, _changes} -> {:ok, r}
      other -> other
    end
  end

  @doc false
  # an Op result as a table: its first list of maps (the result itself, or the first such value of a map, in key
  # order; else the map as one row), columns from the scalar keys of the first 100 rows
  def table(result) do
    {rows, more} = result |> json() |> rows_of() |> Enum.split(@max_rows)
    keys = rows |> Enum.take(100) |> Enum.flat_map(&scalar_keys/1) |> Enum.uniq()

    cols =
      Enum.map(keys, fn k ->
        num? = Enum.all?(Enum.take(rows, 100), &(is_number(&1[k]) or is_nil(&1[k])))
        %{"name" => k, "type" => if(num?, do: "number", else: "text")}
      end)

    {:table, cols, Enum.map(rows, fn r -> Enum.map(keys, &cell(r[&1])) end), more != []}
  end

  defp rows_of(%{} = m), do: with([] <- find_rows(m), do: [m])
  defp rows_of(r), do: find_rows(r)

  defp find_rows([%{} | _] = l), do: Enum.filter(l, &is_map/1)

  defp find_rows(%{} = m) do
    m
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.find_value(fn {_k, v} -> match?([%{} | _], v) && find_rows(v) end)
    |> Kernel.||([])
  end

  defp find_rows(_v), do: []

  defp scalar_keys(row),
    do: for({k, v} <- row, not is_map(v) and not is_list(v), do: k) |> Enum.sort()

  defp cell(v) when is_number(v) or is_nil(v) or is_binary(v), do: v
  defp cell(v), do: to_string(v)

  defp encode("xlsx", spec, blocks, t) do
    sheets =
      for %{data: {:table, cols, rows, _}, title: title} <- blocks,
          do: {:table, title, cols, rows}

    sheets = sheets ++ [{:pairs, "Query", pairs(spec, blocks, t)}]
    zone = spec["options"]["timezone"] || project_zone(t)
    workbook(sheets, zone: zone, title: spec["options"]["title"])
  end

  defp encode("svg", spec, blocks, t) do
    o = spec["options"]

    drawn =
      Enum.map(blocks, fn b ->
        body =
          case {b.chart, b.data} do
            {svg, _} when is_binary(svg) -> {:svg, svg}
            {_, {:table, cols, rows, _}} -> {:table, cols, rows}
            {_, {:text, md}} -> {:text, md}
            {_, {:error, m}} -> {:text, m}
            _ -> nil
          end

        %{placement: b.placement, title: b.title, body: body}
      end)

    {svg, _h} =
      Grid.svg(drawn,
        width: @width,
        theme: o["theme"],
        title: o["title"],
        meta: meta_line(spec, t),
        hidden: spec["hidden"]
      )

    {:ok, svg}
  end

  # `path` is a random name under System.tmp_dir!/0 made here, never input
  # sobelow_skip ["Traversal.FileModule"]
  defp workbook(sheets, opts) do
    path =
      Path.join(System.tmp_dir!(), "ket-dash-#{Base.encode16(:crypto.strong_rand_bytes(8))}.xlsx")

    try do
      with {:ok, _} <- Xlsx.write(path, sheets, opts), do: File.read(path)
    after
      File.rm(path)
    end
  end

  defp meta_line(spec, t) do
    vars = spec["variables"] || %{}

    range =
      case vars do
        %{"date_from" => f, "date_to" => to} when is_binary(f) and is_binary(to) -> "#{f} – #{to}"
        _ -> vars["range"] || "7d"
      end

    Enum.join(
      Enum.reject(
        [
          t.env && t.env.name,
          range,
          spec["options"]["timezone"] || project_zone(t),
          "generated #{String.slice(spec["now"], 0, 16)} UTC"
        ],
        &is_nil/1
      ),
      " · "
    )
  end

  defp pairs(spec, blocks, t) do
    d = spec["dashboard"]

    [
      {"Dashboard", d["name"] || ""},
      {"Id", d["id"] || d["view_key"] || ""},
      {"Environment", t.env && t.env.name},
      {"Variables", Jason.encode!(spec["variables"] || %{})},
      {"Tiles", length(blocks)},
      {"Hidden tiles", Enum.join(spec["hidden"] || [], ", ")},
      {"Truncated", Enum.any?(blocks, &match?(%{data: {:table, _, _, true}}, &1))},
      {"Failed tiles",
       blocks |> Enum.filter(&match?(%{data: {:error, _}}, &1)) |> Enum.map_join(", ", & &1.title)},
      {"Generated at", spec["now"]},
      {"Ket version", to_string(Application.spec(:ket, :vsn))}
    ]
  end

  defp project_zone(t), do: Ket.Tenancy.get_project(t.project_id).timezone || "UTC"

  # a tile's title: its own, else its insight's name, else its widget key or type
  defp tile_title(%{"title" => title}, _t) when is_binary(title) and title != "", do: title

  defp tile_title(%{"insight_id" => id} = tile, t) when is_binary(id) do
    case Saved.get(t.project_id, id) do
      {:ok, i} -> i.name
      _ -> tile["type"]
    end
  end

  defp tile_title(tile, _t), do: tile["widget"] || tile["type"] || "Tile"

  defp filename(title) do
    base =
      (title || "dashboard")
      |> String.replace(~r/[^A-Za-z0-9._\- ]+/, "-")
      |> String.trim("-")
      |> String.trim()
      |> String.slice(0, 80)

    if base =~ ~r/\A[A-Za-z0-9]/, do: base, else: "dashboard"
  end

  defp drop_nil(m), do: m |> Enum.reject(fn {_k, v} -> is_nil(v) end) |> Map.new()
  defp json(m), do: m |> Jason.encode!() |> Jason.decode!()
  defp invalid(m), do: {:error, Error.new(:invalid_input, m)}
end
