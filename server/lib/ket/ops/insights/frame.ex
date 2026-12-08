defmodule Ket.Ops.Insights.Frame do
  @moduledoc """
  Op `insights.frame` (12 §7.1, R-30): a saved insight, an insight AST, a KetQL query or a SQL query as one flat
  table `{fields: [{name, type}], rows: [[…]]}` that Grafana's Infinity data source (backend parser) reads, so
  Grafana panels and Grafana alerting work on Ket data.

  Grafana's `${__from}`, `${__to}` (epoch ms or ISO 8601) and `${__interval_ms}` become the `date_from`, `date_to`
  and `interval` variables (an explicit `variables` entry wins). The table is the one `insights.export` shapes
  ("View as table", `shape` wide or long, the same 100 000 row cap and PII masking), with times as epoch
  milliseconds and field types `time`, `number`, `string`. `records: true` adds the rows as objects keyed by field
  name (Infinity's default JSON parsing needs no column list then).
  """

  alias Ket.Ops.Insights.Export
  alias OpenApiSpex.Schema

  @units [
    {30 * 86_400_000, "month"},
    {7 * 86_400_000, "week"},
    {86_400_000, "day"},
    {3_600_000, "hour"}
  ]

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    @instant %Schema{
      anyOf: [%Schema{type: :integer}, %Schema{type: :string, maxLength: 40}],
      description: "epoch milliseconds (Grafana's ${__from} / ${__to}) or ISO 8601"
    }

    OpenApiSpex.schema(%{
      title: "InsightsFrameInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        insight_id: %Schema{type: :string, description: "a saved insight (`ins_`)"},
        ast: %Schema{
          type: :object,
          additionalProperties: true,
          description: "an insights.query input without env_id"
        },
        ketql: %Schema{type: :string, maxLength: 65_536, description: "a KetQL query"},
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
        from: @instant,
        to: @instant,
        interval_ms: %Schema{
          type: :integer,
          minimum: 1,
          description:
            "Grafana's ${__interval_ms}: the bucket is the largest of minute..month that fits"
        },
        variables: %Schema{
          type: :object,
          additionalProperties: true,
          description:
            "date_from, date_to, interval, filters, tz (and a SQL insight's other variables)"
        },
        params: %Schema{type: :object, additionalProperties: true},
        timezone: %Schema{type: :string, maxLength: 64, description: "IANA zone"},
        shape: %Schema{type: :string, enum: ["wide", "long"]},
        records: %Schema{type: :boolean, description: "also return the rows as objects"}
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "InsightsFrameOutput",
      type: :object,
      properties: %{
        fields: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              name: %Schema{type: :string},
              type: %Schema{type: :string, enum: ["time", "number", "string"]}
            },
            required: [:name, :type]
          }
        },
        rows: %Schema{type: :array, items: %Schema{type: :array, items: %Schema{}}},
        records: %Schema{type: :array, items: %Schema{type: :object}},
        meta: %Schema{
          type: :object,
          properties: %{
            rows: %Schema{type: :integer},
            truncated: %Schema{type: :boolean},
            timezone: %Schema{type: :string, nullable: true}
          }
        }
      },
      required: [:fields, :rows, :meta]
    })
  end

  use Ket.Op,
    name: "insights.frame",
    summary: "An insight or query as a Grafana data frame",
    description: """
    Runs a saved insight (`insight_id`), an insight AST (`ast`), a KetQL query (`ketql`) or a SQL query (`sql`;
    also needs sql:read and pii:read) and returns one flat table: `fields` [{name, type: time|number|string}] and
    `rows` (arrays; times in epoch ms), the table "View as table" shows (`shape` wide or long). Made for Grafana's
    Infinity data source (backend parser, so Grafana alerting works): `from`/`to` take ${__from}/${__to} (epoch
    ms or ISO), `interval_ms` takes ${__interval_ms}; `variables` override date_from, date_to, interval and
    others. `records: true` also returns the rows as objects. At most 100000 rows (`meta.truncated`); values of
    PII-tagged properties are masked without pii:read.
    """,
    permission: "insights:read",
    resource_key: {:insight, {Export, :name_of}},
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/insights/frame"},
    risk: :read,
    toolset: :insights,
    pii_output: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          insight_id: "ins_01h455vb4pex5vsknk084sn02q",
          from: 1_772_323_200_000,
          to: 1_772_496_000_000,
          interval_ms: 86_400_000
        },
        output: %{
          fields: [%{name: "Date", type: "time"}, %{name: "view", type: "number"}],
          rows: [[1_772_323_200_000, 120], [1_772_409_600_000, 132]],
          meta: %{rows: 2, truncated: false, timezone: "UTC"}
        },
        note: "a saved trend for a Grafana time series panel"
      },
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          ketql: "SELECT event, count() AS n FROM events GROUP BY event",
          records: true
        },
        output: %{
          fields: [%{name: "event", type: "string"}, %{name: "n", type: "number"}],
          rows: [["signup", 42]],
          records: [%{"event" => "signup", "n" => 42}],
          meta: %{rows: 1, truncated: false, timezone: nil}
        },
        note: "a KetQL table, also as records"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]

    with :ok <- one_query(input),
         {:ok, vars} <- variables(input),
         {:ok, src} <- Export.source(export_input(input, vars), t),
         :ok <- Export.sql_allowed(actor, src, t),
         spec = spec(input, src, opts[:mask_pii]),
         {:ok, result} <- Export.result(actor, spec, opts),
         {:ok, {cols, rows, truncated}} <- Export.rows(spec, result) do
      {:ok,
       frame(
         cols,
         rows,
         truncated,
         input.records,
         spec["options"]["timezone"] || result[:timezone]
       )}
    end
  end

  @doc """
  The frame of a shaped table (`columns` [{name, type: time|number|text}], `rows`): times from epoch seconds to
  epoch ms, `text` and anything unknown as `string`; `records?` adds the rows as objects.
  """
  @spec frame([map()], [list()], boolean(), boolean() | nil, String.t() | nil) :: map()
  def frame(cols, rows, truncated, records?, zone) do
    types = Enum.map(cols, &type(&1["type"]))
    names = Enum.map(cols, & &1["name"])
    rows = Enum.map(rows, &cells(&1, types))

    out = %{
      fields: Enum.zip_with(names, types, &%{name: &1, type: &2}),
      rows: rows,
      meta: %{rows: length(rows), truncated: truncated, timezone: zone}
    }

    if records?,
      do: Map.put(out, :records, Enum.map(rows, &(names |> Enum.zip(&1) |> Map.new()))),
      else: out
  end

  defp type("time"), do: "time"
  defp type("number"), do: "number"
  defp type(_), do: "string"

  defp cells(row, types), do: Enum.zip_with(row, types, &cell/2)

  defp cell(v, "time") when is_number(v), do: round(v * 1000)
  defp cell(v, "string") when is_binary(v) or is_nil(v), do: v
  defp cell(v, "string") when is_number(v) or is_boolean(v), do: to_string(v)
  defp cell(v, "string"), do: Jason.encode!(v)
  defp cell(v, _type), do: v

  # Grafana's range and interval as the dashboard variables an export source takes; `variables` wins
  defp variables(input) do
    with {:ok, from} <- instant(input.from, "from"),
         {:ok, to} <- instant(input.to, "to") do
      grafana =
        %{"date_from" => from, "date_to" => to, "interval" => interval(input.interval_ms)}
        |> Map.reject(fn {_k, v} -> is_nil(v) end)

      {:ok, Map.merge(grafana, stringify(input.variables || %{}))}
    end
  end

  defp instant(nil, _name), do: {:ok, nil}
  defp instant(ms, _name) when is_integer(ms), do: from_ms(ms)

  defp instant(s, name) when is_binary(s) do
    cond do
      s =~ ~r/\A-?\d{1,16}\z/ ->
        from_ms(String.to_integer(s))

      match?({:ok, _, _}, DateTime.from_iso8601(s)) or match?({:ok, _}, Date.from_iso8601(s)) ->
        {:ok, s}

      true ->
        invalid("#{name}: epoch milliseconds or ISO 8601")
    end
  end

  defp from_ms(ms) do
    case DateTime.from_unix(ms, :millisecond) do
      {:ok, dt} -> {:ok, DateTime.to_iso8601(dt)}
      _ -> invalid("from/to: epoch milliseconds out of range")
    end
  end

  defp interval(nil), do: nil

  defp interval(ms),
    do: Enum.find_value(@units, "minute", fn {size, unit} -> if ms >= size, do: unit end)

  defp one_query(%{sql: %{}, ketql: q}) when is_binary(q),
    do: invalid("give ketql or sql, not both")

  defp one_query(_input), do: :ok

  defp export_input(input, vars) do
    sql =
      cond do
        input.sql -> input.sql
        input.ketql -> %{query: input.ketql, dialect: "ketql"}
        true -> nil
      end

    %{
      insight_id: input.insight_id,
      ast: input.ast,
      sql: sql,
      title: nil,
      params: input.params,
      variables: vars,
      timezone: input.timezone
    }
  end

  defp spec(input, src, mask) do
    %{
      "source" => src,
      "format" => "json",
      "mask" => mask && Enum.sort(MapSet.to_list(mask)),
      "options" => %{
        "locale" => "en-US",
        "shape" => input.shape || "wide",
        "timezone" => input.timezone
      }
    }
  end

  defp stringify(m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)

  defp invalid(m), do: {:error, Ket.Error.new(:invalid_input, m)}
end
