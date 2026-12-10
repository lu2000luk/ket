defmodule Ket.Ops.Insights.Export do
  @moduledoc """
  Op `insights.export` (15 §6.5–§6.7): a saved insight, an insight AST or a SQL query as a file.

  The query runs as the caller (SQL as `insights.run` runs it: `sql:read` and `pii:read`); without `pii:read` the
  values of a breakdown on a PII-tagged property become `[pii n]` labels in every format (OD-26). Tables come from
  the shared shaper (`runtime/render` for insight results, typed SQL columns in Elixir), charts from the render
  worker (`Ket.Scripts.Render`), files from `Ket.Exports.Csv` / `Ket.Exports.Xlsx`. Every file is an ad-hoc export
  row (`exr_`, source `insight_file`, kept 7 days): a sync call records the file it wrote and returns a 24 h link,
  an async one queues `Ket.Pipelines.Jobs.Adhoc`, which calls `write_file/1`. One `read:insights.export` audit row
  per call (format, source, rows, bytes, truncated, surface; never data or SQL text).

  shortcut: `png` and `pdf` answer `unavailable` until the render worker has its PNG and PDF steps (plan 15 §6.3
  as built); `svg` is the chart format meanwhile. Rows: at most 100 000 (`truncated` past that) on both paths;
  bigger raw data goes through `exports.create` (streamed, `data:export`).
  """

  alias Ket.{Actor, Authz, Error, Pipelines, Storage}
  alias Ket.Exports.{Csv, Xlsx}
  alias Ket.Insights.{Saved, SQL}
  alias Ket.Ops.Insights.Run
  alias Ket.Ops.SQL.Common
  alias Ket.Scripts.Render
  alias OpenApiSpex.Schema

  @formats ~w(csv xlsx json svg png pdf)
  @not_built ~w(png pdf)
  @types %{
    "csv" => "text/csv",
    "json" => "application/json",
    "xlsx" => "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
    "svg" => "image/svg+xml",
    "png" => "image/png",
    "pdf" => "application/pdf"
  }
  @max_px 40_000_000
  @inline_max 8 * 1024 * 1024

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "InsightsExportInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        insight_id: %Schema{type: :string, description: "a saved insight (`ins_`)"},
        ast: %Schema{
          type: :object,
          additionalProperties: true,
          description: "an insights.query input without env_id"
        },
        sql: %Schema{
          type: :object,
          properties: %{
            query: %Schema{type: :string, maxLength: 65_536},
            dialect: %Schema{type: :string, enum: ["ketql", "clickhouse", "duckdb", "doris"]},
            params: %Schema{type: :object, additionalProperties: true},
            variables: %Schema{type: :object, additionalProperties: true}
          },
          required: [:query],
          additionalProperties: false
        },
        viz: %Schema{
          type: :object,
          additionalProperties: true,
          description: "chart options (default the saved insight's)"
        },
        format: %Schema{type: :string, enum: ["csv", "xlsx", "json", "svg", "png", "pdf"]},
        theme: %Schema{
          description: "light (default), dark or a {background, accent, contrast} theme triple"
        },
        scale: %Schema{type: :integer, minimum: 1, maximum: 3},
        width: %Schema{type: :integer, minimum: 16, maximum: 4096, description: "px, default 960"},
        height: %Schema{
          type: :integer,
          minimum: 16,
          maximum: 4096,
          description: "px, default 540"
        },
        locale: %Schema{type: :string, maxLength: 35},
        timezone: %Schema{type: :string, maxLength: 64, description: "IANA zone"},
        variables: %Schema{
          type: :object,
          additionalProperties: true,
          description: "date_from, date_to, interval (and a SQL insight's other variables)"
        },
        params: %Schema{type: :object, additionalProperties: true},
        segment: %Schema{type: :string, maxLength: 200},
        title: %Schema{type: :string, maxLength: 200},
        include: %Schema{
          type: :object,
          properties: %{
            table: %Schema{type: :boolean},
            chart: %Schema{type: :boolean},
            metadata: %Schema{type: :boolean}
          },
          additionalProperties: false
        },
        shape: %Schema{type: :string, enum: ["wide", "long"]},
        paper: %Schema{type: :string, enum: ["a4", "letter"]},
        orientation: %Schema{type: :string, enum: ["portrait", "landscape"]},
        async: %Schema{type: :boolean},
        inline: %Schema{type: :boolean},
        store: %Schema{
          type: :boolean,
          description: "false (with inline): only content_base64, no stored file, exr_ row or url"
        }
      },
      required: [:env_id, :format],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "InsightsExportOutput",
      type: :object,
      properties: %{
        status: %Schema{type: :string, enum: ["done", "running"]},
        export_id: %Schema{
          type: :string,
          description: "`exr_` id (exports.get_adhoc, exports.download)"
        },
        name: %Schema{type: :string},
        content_type: %Schema{type: :string},
        bytes: %Schema{type: :integer, nullable: true},
        rows: %Schema{type: :integer, nullable: true},
        truncated: %Schema{type: :boolean},
        url: %Schema{type: :string, description: "signed download link, 24 h"},
        expires_at: %Schema{type: :string, format: :"date-time"},
        content_base64: %Schema{
          type: :string,
          description: "the file, with inline: true (≤ 8 MiB)"
        }
      },
      required: [:status, :name, :content_type]
    })
  end

  use Ket.Op,
    name: "insights.export",
    summary: "Export an insight as a file",
    description: """
    Exports a saved insight (`insight_id`), an insight AST (`ast`, as insights.query takes it) or a SQL query
    (`sql`; also needs sql:read and pii:read) as `format` csv (the table as "View as table" shows it, ISO times,
    formula-looking text defused), xlsx (Data and Query sheets, typed cells), json ({columns, rows}) or svg (the
    chart; `theme`, `width` × `height`, `locale`, `timezone`, `segment`). `variables` override date_from, date_to
    and interval; `shape: long` gives one row per (bucket, series). At most 100000 rows (`truncated`). Without
    pii:read, values of PII-tagged properties (breakdowns, correlated properties) are masked. Returns a signed 24 h `url` (`inline: true`:
    also `content_base64`, ≤ 8 MiB; with `store: false` only that, no file or link); `async: true` returns {status: running, export_id}: poll exports.get_adhoc
    (export.succeeded webhook). png and pdf are not available on this server yet.
    """,
    permission: "insights:read",
    resource_key: {:insight, {__MODULE__, :name_of}},
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/insights/export"},
    risk: :read,
    toolset: :insights,
    audit_read: true,
    pii_output: true,
    long_running: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          insight_id: "ins_01h455vb4pex5vsknk084sn02q",
          format: "csv"
        },
        output: %{
          status: "done",
          export_id: "exr_01h455vb4pex5vsknk084sn02r",
          name: "Signups.csv",
          content_type: "text/csv",
          bytes: 1240,
          rows: 30,
          truncated: false,
          url: "https://ket.example.com/api/v1/objects/eyJrIjoi.c2ln",
          expires_at: "2026-03-02T10:00:05.000Z"
        },
        note: "a saved insight as CSV"
      },
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          sql: %{query: "SELECT event, count() AS n FROM events GROUP BY event"},
          format: "xlsx",
          async: true
        },
        output: %{
          status: "running",
          export_id: "exr_01h455vb4pex5vsknk084sn02r",
          name: "query.xlsx",
          content_type: @types["xlsx"]
        },
        note: "a SQL query as XLSX in the background"
      }
    ]

  @doc false
  # R-19 `resource_key`: the saved insight's name (nil for an AST or SQL source)
  def name_of(%{insight_id: id}, target) when is_binary(id) do
    case Saved.get(target.project_id, id) do
      {:ok, i} -> i.name
      _ -> nil
    end
  end

  def name_of(_input, _target), do: nil

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]

    with {:ok, src} <- source(input, t),
         :ok <- sql_allowed(actor, src, t),
         {:ok, spec} <- spec(input, src, opts[:mask_pii]) do
      cond do
        input.async -> queue(actor, t, spec)
        input.store == false and input.inline -> unstored(actor, spec, opts)
        input.store == false -> invalid("store: false needs inline: true")
        true -> sync(actor, spec, input, opts)
      end
    end
  end

  # ---- source and spec ----

  @doc false
  # the export source of an input with exactly one of insight_id, ast or sql (`insights.frame` too)
  def source(%{insight_id: id, ast: nil, sql: nil} = input, t) when is_binary(id) do
    with {:ok, i} <- Saved.get(t.project_id, id), do: saved(i, input)
  end

  def source(%{insight_id: nil, ast: %{} = q, sql: nil} = input, _t),
    do: ast(json(q), nil, input, %{"name" => input.title})

  def source(%{insight_id: nil, ast: nil, sql: %{} = s} = input, _t) do
    s = json(s)

    {:ok,
     %{
       "type" => "sql",
       "name" => input.title,
       "viz" => nil,
       "query" => %{
         "query" => s["query"],
         "dialect" => s["dialect"],
         "params" => Map.merge(s["params"] || %{}, input.params || %{}),
         "variables" => Map.merge(s["variables"] || %{}, input.variables || %{})
       }
     }}
  end

  def source(_input, _t),
    do: invalid("give exactly one of insight_id, ast or sql")

  @doc false
  # a saved insight as an export source (`dashboards.export` too); `input` carries `params` and `variables`
  def saved(%{query: %{"kind" => "sql"} = q} = i, input) do
    defaults = for {k, %{} = p} <- q["params"] || %{}, into: %{}, do: {k, p["default"]}

    {:ok,
     %{
       "type" => "sql",
       "insight_id" => i.id,
       "name" => i.name,
       "viz" => q["viz"],
       "query" => %{
         "query" => q["query"],
         "dialect" => q["dialect"],
         "params" => Map.merge(defaults, input.params || %{}),
         "variables" => input.variables || %{}
       }
     }}
  end

  def saved(%{query: q} = i, input),
    do: ast(Map.delete(q, "viz"), q["viz"], input, %{"insight_id" => i.id, "name" => i.name})

  # dashboard-style variables over an AST: date_from/date_to/interval; `timezone` is the range's zone
  defp ast(q, viz, input, extra) do
    vars = input.variables || %{}
    range = Map.merge(q["date_range"] || %{}, dates(vars))
    range = if input.timezone, do: Map.put(range, "timezone", input.timezone), else: range
    q = if range == %{}, do: q, else: Map.put(q, "date_range", range)
    q = if vars["interval"], do: Map.put(q, "interval", vars["interval"]), else: q
    {:ok, Map.merge(%{"type" => "ast", "query" => q, "viz" => viz}, extra)}
  end

  defp dates(vars) do
    for {from, to} <- [{"date_from", "from"}, {"date_to", "to"}],
        is_binary(vars[from]),
        into: %{},
        do: {to, vars[from]}
  end

  @doc false
  # a SQL source also needs sql:read (and the row policy of `Ket.Ops.SQL.Common`)
  def sql_allowed(actor, %{"type" => "sql"}, t) do
    if Authz.can?(actor, "sql:read", t),
      do: Common.rows_allowed(actor, t),
      else:
        {:error, Error.new(:forbidden, "a SQL export needs sql:read", %{permission: "sql:read"})}
  end

  def sql_allowed(_actor, _src, _t), do: :ok

  @doc false
  # the stored export spec of a source (`shares.export` builds its own source); checks format, size and zone
  def spec(input, src, mask) do
    o =
      Map.merge(
        %{"scale" => 1, "width" => 960, "height" => 540, "locale" => "en-US", "shape" => "wide"},
        drop_nil(%{
          "theme" => input.theme,
          "scale" => input.scale,
          "width" => input.width,
          "height" => input.height,
          "locale" => input.locale,
          "timezone" => input.timezone,
          "segment" => input.segment,
          "title" => input.title || src["name"],
          "shape" => input.shape
        })
      )

    with :ok <- check(input.format, o) do
      {:ok,
       %{
         "source" => Map.put(src, "viz", if(input.viz, do: json(input.viz), else: src["viz"])),
         "format" => input.format,
         "mask" => mask && Enum.sort(MapSet.to_list(mask)),
         "options" => Map.put(o, "include", json(input.include || %{}))
       }}
    end
  end

  defp check(format, o) do
    %{"width" => w, "height" => h, "scale" => scale} = o

    cond do
      format in @not_built ->
        {:error,
         Error.new(
           :unavailable,
           "#{format} exports need the render worker's image step, which this server does not have yet: use svg, csv, xlsx or json"
         )}

      w * h * scale * scale > @max_px ->
        invalid("width × height × scale² is over 40 megapixels")

      o["timezone"] && not zone?(o["timezone"]) ->
        invalid("timezone: unknown IANA zone #{o["timezone"]}")

      true ->
        :ok
    end
  end

  defp zone?(tz), do: match?({:ok, _}, DateTime.shift_zone(DateTime.utc_now(), tz))

  # ---- sync and async ----

  @doc false
  # writes the file now, records its `exr_` row and answers the Op output with its audit changes
  def sync(actor, spec, input, opts) do
    t = opts[:target]

    with {:ok, file} <- build(actor, spec, opts),
         {:ok, x} <-
           Pipelines.record_adhoc(t, actor, %{
             source: stored(spec),
             format: String.to_existing_atom(spec["format"]),
             filename: filename(spec),
             body: file.body,
             rows: file.rows,
             keep_s: Map.get(input, :keep_s)
           }),
         {:ok, link} <- Pipelines.adhoc_download(t, x.id) do
      out = %{
        status: "done",
        export_id: x.id,
        name: x.filename,
        content_type: @types[spec["format"]],
        bytes: x.bytes,
        rows: file.rows,
        truncated: file.truncated,
        url: link.url,
        expires_at: link.expires_at
      }

      out =
        if input.inline && x.bytes <= @inline_max,
          do: Map.put(out, :content_base64, Base.encode64(IO.iodata_to_binary(file.body))),
          else: out

      {:ok, out, changes(spec, actor, out)}
    end
  end

  # `store: false` (scripts' insights.run): the file inline only, no storage, `adhoc_exports` row or link
  defp unstored(actor, spec, opts) do
    with {:ok, file} <- build(actor, spec, opts) do
      body = IO.iodata_to_binary(file.body)

      if byte_size(body) > @inline_max do
        invalid("the file is over 8 MiB: export it with store: true")
      else
        out = %{
          status: "done",
          name: "#{filename(spec)}.#{spec["format"]}",
          content_type: @types[spec["format"]],
          bytes: byte_size(body),
          rows: file.rows,
          truncated: file.truncated,
          content_base64: Base.encode64(body)
        }

        {:ok, out, changes(spec, actor, out)}
      end
    end
  end

  defp queue(actor, t, spec) do
    with {:ok, x} <-
           Pipelines.create_adhoc(t, actor, %{
             source: stored(spec),
             format: spec["format"],
             filename: filename(spec)
           }) do
      out = %{
        status: "running",
        export_id: x.id,
        name: x.filename,
        content_type: @types[spec["format"]]
      }

      {:ok, out, changes(spec, actor, out)}
    end
  end

  defp stored(spec), do: Map.put(spec, "kind", "insight_file")

  @doc false
  # one attempt of an async export (`Ket.Pipelines` calls it at run time for `insight_file` rows): the checks ran
  # when it was queued; the query runs as `system` with the caller's masking
  def write_file(%{source: spec} = x) do
    conf = Application.get_env(:ket, Ket.Pipelines, [])
    actor = %Actor{kind: :system, id: "system", request_id: x.id}

    with {:ok, t} <- Ket.Ops.resolve(:environment, %{env_id: x.env_id}),
         opts =
           [target: t] ++
             if(conf[:read_conn], do: [conn: conf[:read_conn]], else: []) ++
             Keyword.take(conf, [:admin_conn]),
         {:ok, file} <- build(actor, spec, opts),
         key = Storage.key(x, "exports", x.id, spec["format"], x.inserted_at),
         {:ok, bytes} <- put(key, file.body) do
      {:ok, %{rows: file.rows, bytes: bytes, key: key}}
    else
      {:error, %Error{message: m}} -> {:error, m}
      {:error, m} when is_binary(m) -> {:error, m}
    end
  end

  defp put(key, body) do
    case Storage.put(key, body) do
      {:ok, _} = ok -> ok
      {:error, _} -> {:error, "could not write the export file"}
    end
  end

  defp changes(spec, actor, out) do
    src = spec["source"]

    ref =
      case src do
        %{"insight_id" => id} when is_binary(id) -> %{insight_id: id}
        %{"type" => "sql", "query" => q} -> %{sql_sha256: sha(q["query"] || "")}
        %{"query" => q} -> %{ast_sha256: sha(Jason.encode!(q))}
      end

    %{
      format: [nil, spec["format"]],
      source: [nil, ref],
      export_id: [nil, out[:export_id]],
      rows: [nil, out[:rows]],
      bytes: [nil, out[:bytes]],
      truncated: [nil, out[:truncated] || false],
      outcome: [nil, out.status],
      surface: [nil, to_string(actor.via || actor.kind)]
    }
  end

  defp sha(text), do: :sha256 |> :crypto.hash(text) |> Base.encode16(case: :lower)

  # ---- build: query, mask, shape, encode ----

  @doc false
  # the file of `spec` as `%{body, rows, truncated}`, querying as `actor` (opts carry the target and test pools)
  def build(actor, spec, opts) do
    with {:ok, result} <- result(actor, spec, opts), do: encode(spec, result, opts[:target])
  end

  @doc false
  # the (masked) query result of `spec` as `actor`
  def result(actor, spec, opts) do
    with {:ok, result} <- query(actor, spec["source"], spec["options"], opts),
         do: {:ok, mask(result, spec)}
  end

  defp query(actor, %{"type" => "ast", "query" => q}, _o, opts),
    do: Run.run_ast(actor, q, false, opts)

  defp query(actor, %{"type" => "sql", "query" => q}, o, opts) do
    ro = Keyword.put(Common.run_opts(actor, opts), :op, "insights.export")
    ro = if o["timezone"], do: Keyword.put(ro, :timezone, o["timezone"]), else: ro

    input = %{
      query: q["query"],
      dialect: q["dialect"],
      params: q["params"] || %{},
      variables: q["variables"] || %{}
    }

    SQL.download(input, ro, "rows")
  end

  @doc false
  # OD-26: values of PII-tagged properties show `[pii n]` labels (one per distinct value, so series stay apart): a
  # breakdown on such a property, and the `value` of a correlation row whose `prop` is one
  def mask(result, %{"mask" => [_ | _] = keys, "source" => %{"type" => "ast", "query" => q}}) do
    bd? =
      case q do
        %{"breakdown" => %{"prop" => p}} -> p in keys
        _ -> false
      end

    elem(relabel(result, {bd?, keys}, %{}), 0)
  end

  def mask(result, _spec), do: result

  defp relabel(%{} = m, ctx, acc) when not is_struct(m) do
    Enum.reduce(m, {%{}, acc}, fn {k, v}, {out, acc} ->
      {v, acc} =
        if is_binary(v) and pii_key?(m, k, ctx),
          do: pii_label(v, acc),
          else: relabel(v, ctx, acc)

      {Map.put(out, k, v), acc}
    end)
  end

  defp relabel(l, ctx, acc) when is_list(l), do: Enum.map_reduce(l, acc, &relabel(&1, ctx, &2))
  defp relabel(v, _ctx, acc), do: {v, acc}

  defp pii_key?(_m, k, {true, _keys}) when k in [:breakdown, "breakdown"], do: true

  defp pii_key?(m, k, {_bd?, keys}) when k in [:value, "value"],
    do: (Map.get(m, :prop) || Map.get(m, "prop")) in keys

  defp pii_key?(_m, _k, _ctx), do: false

  defp pii_label(v, acc) do
    case acc do
      %{^v => label} -> {label, acc}
      _ -> {"[pii #{map_size(acc) + 1}]", Map.put(acc, v, "[pii #{map_size(acc) + 1}]")}
    end
  end

  defp encode(%{"format" => "svg"} = spec, result, _t) do
    with {:ok, svg} <- chart(spec, result), do: {:ok, %{body: svg, rows: nil, truncated: false}}
  end

  defp encode(spec, result, t) do
    with {:ok, {cols, rows, truncated}} <- rows(spec, result) do
      zone = spec["options"]["timezone"] || result[:timezone] || project_zone(t)

      body =
        case spec["format"] do
          "csv" -> {:ok, Csv.encode(cols, rows, zone)}
          "json" -> {:ok, Jason.encode!(%{columns: cols, rows: rows, truncated: truncated})}
          "xlsx" -> xlsx(spec, result, t, {cols, rows, truncated}, zone)
        end

      with {:ok, body} <- body, do: {:ok, %{body: body, rows: length(rows), truncated: truncated}}
    end
  end

  @doc false
  # the chart of a result as SVG (the render worker; `options` width, height, theme, locale, timezone, segment)
  def chart(spec, result) do
    o = spec["options"]
    src = spec["source"]

    input = %{
      source: if(src["type"] == "sql", do: :sql, else: :insight),
      result: result,
      viz: src["viz"],
      want: [:svg],
      theme: o["theme"] || "light",
      width: o["width"],
      height: o["height"],
      locale: o["locale"],
      timezone: o["timezone"] || result[:timezone],
      segment: o["segment"]
    }

    case Render.render(drop_nil(input)) do
      {:ok, %{"svg" => svg}} when is_binary(svg) ->
        {:ok, svg}

      {:ok, _} ->
        invalid("this viz draws no chart (a table or number): export csv, xlsx or json")

      {:error, _} = e ->
        e
    end
  end

  @doc false
  # the shaped table of a result, cut at the row limit: `{columns, rows, truncated}`
  def rows(spec, result) do
    with {:ok, table} <- table(spec, result) do
      {rows, more} = Enum.split(table["rows"], max_rows())
      truncated = more != [] or match?(%{meta: %{truncated: true}}, result)
      {:ok, {table["columns"], rows, truncated}}
    end
  end

  defp max_rows, do: Keyword.get(Application.get_env(:ket, __MODULE__, []), :max_rows, 100_000)

  defp project_zone(t), do: Ket.Tenancy.get_project(t.project_id).timezone || "UTC"

  defp table(%{"source" => %{"type" => "sql"}}, r), do: {:ok, sql_table(r)}

  defp table(spec, result) do
    o = spec["options"]

    input =
      drop_nil(%{
        source: :insight,
        result: result,
        want: [:table],
        locale: o["locale"],
        timezone: o["timezone"] || result[:timezone]
      })

    with {:ok, %{"table" => t}} <- Render.render(input) do
      {:ok, if(o["shape"] == "long", do: long(t), else: t)}
    end
  end

  @doc false
  # `shape: long` (15 §6.1, chart-render's `toLong`): the leading non-numeric columns are the keys, every other
  # column becomes one (keys…, Series, Value) row
  def long(%{"columns" => cols, "rows" => rows}) do
    keys = max(1, Enum.find_index(cols, &(&1["type"] not in ["time", "text"])) || length(cols))
    {head, rest} = Enum.split(cols, keys)

    %{
      "columns" =>
        head ++
          [
            %{"name" => "Series", "type" => "text"},
            %{"name" => "Value", "type" => (List.first(rest) || %{})["type"] || "number"}
          ],
      "rows" =>
        for(
          row <- rows,
          {c, v} <- Enum.zip(rest, Enum.drop(row, keys)),
          do: Enum.take(row, keys) ++ [c["name"], v]
        )
    }
  end

  @doc false
  # a SQL result as a shaped table: numbers typed (64-bit integers arrive as text), Date/DateTime as epoch seconds
  # in the column's zone (UTC when the type names none), everything else text
  def sql_table(%{columns: cols, rows: rows}) do
    kinds = Enum.map(cols, &sql_kind(col(&1, :type)))

    %{
      "columns" =>
        Enum.zip_with(cols, kinds, fn c, {type, _} ->
          %{"name" => col(c, :name), "type" => type}
        end),
      "rows" => rows |> Enum.map_reduce(MapSet.new(), &sql_row(&1, kinds, &2)) |> elem(0)
    }
  end

  defp col(c, k), do: Map.get(c, k) || Map.get(c, Atom.to_string(k))

  defp sql_kind(type) do
    base = unwrap(to_string(type))

    # ClickHouse (Int64, Float64, Decimal(9, 2), DateTime64(3, 'UTC')) and DuckDB (BIGINT, UHUGEINT, DOUBLE,
    # DECIMAL(18,3), TIMESTAMP WITH TIME ZONE) names; Doris reports none (text). Not Interval*/TIME (of day).
    cond do
      number_type?(base) ->
        {"number", nil}

      base =~ ~r/\A(Date(Time)?\d*|TIMESTAMP(_S|_MS|_NS|TZ)?)(\(|\s|\z)/i ->
        {"time", zone_of(base)}

      true ->
        {"text", nil}
    end
  end

  defp number_type?(t),
    do:
      t =~ ~r/\A(U?Int|Float|Decimal)\d*(\(|\z)/i or
        t =~ ~r/\A(U?(TINY|SMALL|BIG|HUGE)?INT(EGER)?|DOUBLE|REAL|NUMERIC)(\(|\z)/i

  defp unwrap(type) do
    case Regex.run(~r/\A(?:Nullable|LowCardinality)\((.*)\)\z/, type) do
      [_, inner] -> unwrap(inner)
      _ -> type
    end
  end

  defp zone_of(type) do
    case Regex.run(~r/'([^']+)'/, type) do
      [_, z] -> z
      _ -> "Etc/UTC"
    end
  end

  # `seen`: the {column, text} of ambiguous local times met so far (a DST fall-back hour): the first is the earlier
  # instant, a repeat the later one
  defp sql_row(row, kinds, seen) do
    row
    |> Enum.zip(kinds)
    |> Enum.with_index()
    |> Enum.map_reduce(seen, fn {{v, kind}, i}, seen -> sql_cell(v, kind, {i, seen}) end)
  end

  defp sql_cell(v, {"time", zone}, {i, seen}) when is_binary(v) do
    case epoch(v, zone) do
      {:ambiguous, first, second} ->
        if MapSet.member?(seen, {i, v}),
          do: {second, seen},
          else: {first, MapSet.put(seen, {i, v})}

      nil ->
        {v, seen}

      s ->
        {s, seen}
    end
  end

  defp sql_cell(v, kind, {_i, seen}), do: {sql_cell(v, kind), seen}

  defp sql_cell(v, {"number", _}) when is_binary(v) do
    case Float.parse(v) do
      {f, ""} -> if String.contains?(v, [".", "e", "E"]), do: f, else: String.to_integer(v)
      _ -> v
    end
  end

  defp sql_cell(v, _kind), do: v

  defp epoch(v, zone) do
    naive =
      case Date.from_iso8601(v) do
        {:ok, d} -> NaiveDateTime.new(d, ~T[00:00:00])
        _ -> NaiveDateTime.from_iso8601(String.replace(v, " ", "T", global: false))
      end

    case naive do
      {:ok, n} -> zoned(DateTime.from_naive(n, zone))
      _ -> nil
    end
  end

  defp zoned({:ok, dt}), do: seconds(dt)
  # a local time skipped by DST: the instant just after the gap
  defp zoned({:gap, _before, later}), do: seconds(later)
  defp zoned({:ambiguous, first, second}), do: {:ambiguous, seconds(first), seconds(second)}
  defp zoned(_), do: nil

  defp seconds(dt) do
    ms = DateTime.to_unix(dt, :millisecond)
    if rem(ms, 1000) == 0, do: div(ms, 1000), else: ms / 1000
  end

  # sheets Data (typed) and Query (what was exported); the Chart sheet needs the PNG step (not built)
  # `path` is a random name under System.tmp_dir!/0 made here, never input
  # sobelow_skip ["Traversal.FileModule"]
  defp xlsx(spec, result, t, {cols, rows, truncated}, zone) do
    inc = spec["options"]["include"]
    data = if inc["table"] == false, do: [], else: [{:table, "Data", cols, rows}]

    meta =
      if inc["metadata"] == false,
        do: [],
        else: [{:pairs, "Query", pairs(spec, result, t, zone, truncated)}]

    sheets = if data ++ meta == [], do: [{:table, "Data", cols, rows}], else: data ++ meta

    path =
      Path.join(
        System.tmp_dir!(),
        "ket-export-#{Base.encode16(:crypto.strong_rand_bytes(8))}.xlsx"
      )

    try do
      with {:ok, _} <- Xlsx.write(path, sheets, zone: zone, title: spec["options"]["title"]),
           do: File.read(path)
    after
      File.rm(path)
    end
  end

  defp pairs(spec, result, t, zone, truncated) do
    src = spec["source"]
    {kind, range, text} = described(src)
    meta = Map.get(result, :meta) || %{}

    [
      {"Name", src["name"] || ""},
      {"Insight", src["insight_id"] || ""},
      {"Kind", kind},
      {"Environment", t.env && t.env.name},
      {"Range", range},
      {"Time zone", zone},
      {"Query", text},
      {"Truncated", truncated},
      {"Sampled", Map.get(meta, :sampled) == true},
      {"Cached", Map.get(meta, :cached) == true},
      {"Generated at", DateTime.to_iso8601(DateTime.utc_now())},
      {"Ket version", to_string(Application.spec(:ket, :vsn))}
    ]
  end

  defp described(%{"type" => "sql", "query" => q}),
    do: {"sql", Jason.encode!(q["variables"]), q["query"]}

  defp described(%{"query" => q}),
    do: {q["kind"], Jason.encode!(q["date_range"]), Jason.encode!(q)}

  defp filename(spec) do
    base =
      (spec["options"]["title"] ||
         if(spec["source"]["type"] == "sql", do: "query", else: "insight"))
      |> String.replace(~r/[^A-Za-z0-9._\- ]+/, "-")
      |> String.trim("-")
      |> String.trim()
      |> String.slice(0, 80)

    if base =~ ~r/\A[A-Za-z0-9]/, do: base, else: "insight"
  end

  defp drop_nil(m), do: m |> Enum.reject(fn {_k, v} -> is_nil(v) end) |> Map.new()

  defp json(m), do: m |> Jason.encode!() |> Jason.decode!()

  defp invalid(m), do: {:error, Error.new(:invalid_input, m)}

  @doc false
  def formats, do: @formats
end
