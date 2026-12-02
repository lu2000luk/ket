defmodule Ket.Ops.Events.Volume do
  @moduledoc """
  Op `events.volume` (02 §13: "volume per env is shown from `event_hourly`"): event counts and unique users per
  event name and hour or day, read from the rollup (bot traffic excluded).
  """

  alias Ket.Error
  alias Ket.Ops.Insights.Query
  alias OpenApiSpex.Schema

  @day_ms 86_400_000
  @max_span_ms 400 * 86_400_000

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "EventsVolumeInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        from: %Schema{
          type: :string,
          format: :"date-time",
          description: "inclusive; default to - 7 days"
        },
        to: %Schema{type: :string, format: :"date-time", description: "exclusive; default now"},
        interval: %Schema{type: :string, enum: ["hour", "day", "total"], default: "day"},
        event: %Schema{
          type: :array,
          maxItems: 50,
          items: %Schema{type: :string, maxLength: 200},
          description: "only these names"
        },
        limit: %Schema{type: :integer, minimum: 1, maximum: 10_000, default: 1000}
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "EventsVolumeOutput",
      type: :object,
      properties: %{
        rows: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              event: %Schema{type: :string},
              bucket: %Schema{type: :string, format: :"date-time", nullable: true},
              count: %Schema{type: :integer},
              users: %Schema{type: :integer, description: "approximate unique users (uniq)"}
            }
          }
        }
      },
      required: [:rows]
    })
  end

  use Ket.Op,
    name: "events.volume",
    summary: "Event volume of an environment",
    description: """
    Counts and approximate unique users per event name, per hour, day or in total, from the hourly rollup (bot
    traffic excluded). Default range: the last 7 days (at most 400 days). Filters: event (names), limit. Rows are
    by bucket, then by count descending; interval total has no bucket.
    """,
    permission: "events:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/events/volume"},
    risk: :read,
    toolset: :events,
    core: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", interval: "total"},
        output: %{
          rows: [
            %{event: "signup", bucket: nil, count: 120, users: 98},
            %{event: "$pageview", bucket: nil, count: 5400, users: 830}
          ]
        },
        note: "last 7 days"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    to =
      if input.to,
        do: DateTime.to_unix(input.to, :millisecond),
        else: System.os_time(:millisecond)

    from = if input.from, do: DateTime.to_unix(input.from, :millisecond), else: to - 7 * @day_ms

    if to <= from or to - from > @max_span_ms do
      {:error, Error.new(:invalid_input, "the range must be positive and at most 400 days")}
    else
      query(opts, input, from, to)
    end
  end

  defp query(opts, input, from, to) do
    {:ok, env} = Ket.ID.decode(opts[:target].env_id, "env")
    db = Query.database()

    bucket = bucket(input.interval || "day")

    names = if input.event, do: "AND event IN {events:Array(String)}", else: ""

    sql = """
    SELECT event, #{bucket} AS b, sum(count) AS n, uniqMerge(users)
    FROM #{db}.event_hourly
    WHERE env_id = {env:UUID}
      AND hour >= toStartOfHour(fromUnixTimestamp64Milli({from:Int64}, 'UTC'))
      AND hour < fromUnixTimestamp64Milli({to:Int64}, 'UTC') #{names}
    GROUP BY event, b
    ORDER BY b, n DESC, event
    LIMIT {limit:UInt32}
    """

    params = %{
      "env" => Ecto.UUID.load!(env),
      "from" => from,
      "to" => to,
      "events" => input.event || [],
      "limit" => input.limit || 1000
    }

    conn = Keyword.get(opts, :conn, :read)

    case Ket.Analytics.query({sql, params}, conn: conn, settings: [readonly: 2]) do
      {:ok, %Ket.Analytics.Result{rows: rows}} ->
        {:ok, %{rows: Enum.map(rows, &row(&1, input.interval == "total"))}}

      {:error, e} ->
        {:error, Error.ch_unavailable(__MODULE__, e)}
    end
  catch
    :exit, e -> {:error, Error.ch_unavailable(__MODULE__, {:exit, e})}
  end

  defp row([e, b, n, u], total?),
    do: %{event: e, bucket: if(total?, do: nil, else: iso(b)), count: n, users: u}

  defp bucket("hour"), do: "hour"
  defp bucket("day"), do: "toStartOfDay(hour)"
  defp bucket("total"), do: "toDateTime(0, 'UTC')"

  defp iso(%DateTime{} = t), do: DateTime.to_iso8601(t)
  defp iso(%NaiveDateTime{} = t), do: NaiveDateTime.to_iso8601(t) <> "Z"
end
