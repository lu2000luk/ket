defmodule Ket.Ops.AI.Spend do
  @moduledoc false
  alias OpenApiSpex.Schema

  @doc false
  def value,
    do: %Schema{
      type: :object,
      properties: %{
        window_start: %Schema{type: :string, format: :"date-time"},
        requests: %Schema{type: :integer},
        tokens: %Schema{type: :integer},
        cost_micros: %Schema{type: :integer}
      }
    }

  @doc false
  def example_value(start, r, t, c),
    do: %{window_start: start, requests: r, tokens: t, cost_micros: c}
end

defmodule Ket.Ops.AI.Spend.Current do
  @moduledoc "Op `ai_spend.current` (04 §10.1, §18.1): the live counters scripts see as ctx.spending."
  alias Ket.AI.{Spend, Window}
  alias Ket.Error
  alias Ket.Ops.AI.Spend, as: S
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiSpendCurrentInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        user_id: %Schema{type: :string, description: "one end user (`usr_...`)"},
        key_id: %Schema{type: :string, description: "one API key (`key_...`)"},
        alias_id: %Schema{type: :string, description: "one model alias (`mdl_...`)"},
        app: %Schema{
          type: :string,
          maxLength: 128,
          description: "one app (ket-app, X-Title or HTTP-Referer host)"
        }
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiSpendCurrentOutput",
      type: :object,
      properties: %{
        scope: %Schema{type: :string, enum: ["env", "user", "key", "alias", "app"]},
        id: %Schema{type: :string, nullable: true},
        timezone: %Schema{type: :string},
        windows: %Schema{
          type: :object,
          properties: %{
            minute: S.value(),
            hour: S.value(),
            day: S.value(),
            week: S.value(),
            month: S.value(),
            year: S.value()
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "ai_spend.current",
    summary: "Read live AI spend counters",
    description: """
    Live AI proxy spend of the environment (or of one user_id, key_id, alias_id or app; at most one) in the current
    minute, hour, day, week, month and year windows: requests, tokens (input + output + cache reads and writes)
    and cost_micros (micro-USD). Windows are calendar-aligned in the project timezone (minute and hour on the
    clock, day/week/month/year from local midnight, weeks start Monday). These are the numbers scripts read as
    ctx.spending and ctx.user.spending and that budgets check.
    """,
    permission: "ai:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/ai/spend/current"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{
          scope: "env",
          id: nil,
          timezone: "UTC",
          windows: %{
            minute: S.example_value("2026-03-01T10:15:00Z", 2, 900, 1_800),
            hour: S.example_value("2026-03-01T10:00:00Z", 40, 18_000, 36_000),
            day: S.example_value("2026-03-01T00:00:00Z", 300, 140_000, 280_000),
            week: S.example_value("2026-02-23T00:00:00Z", 2_100, 990_000, 1_980_000),
            month: S.example_value("2026-03-01T00:00:00Z", 300, 140_000, 280_000),
            year: S.example_value("2026-01-01T00:00:00Z", 18_000, 8_400_000, 16_800_000)
          }
        },
        note: "the environment's spend"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    env_id = opts[:target].env_id

    picked =
      for {s, k, p} <- [
            {:user, :user_id, "usr"},
            {:key, :key_id, "key"},
            {:alias, :alias_id, "mdl"},
            {:app, :app, nil}
          ],
          v = Map.get(input, k),
          do: {s, v, p}

    case picked do
      [] ->
        {:ok, view(env_id, :env, nil)}

      [{:app, app, nil}] ->
        {:ok, view(env_id, :app, app)}

      [{scope, id, prefix}] ->
        case Ket.ID.decode(id, prefix) do
          {:ok, _} -> {:ok, view(env_id, scope, id)}
          :error -> {:error, Error.new(:invalid_input, "#{scope}_id is not a #{prefix}_ id")}
        end

      _ ->
        {:error, Error.new(:invalid_input, "give at most one of user_id, key_id, alias_id, app")}
    end
  end

  defp view(env_id, scope, id) do
    tz = Spend.tz(env_id)
    now = System.os_time(:second)
    counters = Spend.current(env_id, scope, id, wait: true, at: now)

    windows =
      Map.new(Window.units(), fn u ->
        v = counters[u]
        start = DateTime.from_unix!(Window.start(u, now, tz))
        {u, Map.put(v, :window_start, start)}
      end)

    %{scope: Atom.to_string(scope), id: id, timezone: tz, windows: windows}
  end
end

defmodule Ket.Ops.AI.Spend.Query do
  @moduledoc "Op `ai_spend.query` (04 §18.1): AI spend per window, optionally grouped."
  alias Ket.AI.Observe.Read
  alias Ket.AI.{Spend, Window}
  alias Ket.Error
  alias OpenApiSpex.Schema

  @units ~w(minute hour day week month year)
  @groups %{
    "key" => :key,
    "user" => :user,
    "alias" => :alias,
    "model" => :model,
    "provider" => :provider,
    "app" => :app
  }
  @max_minutes 1_440

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiSpendQueryInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        period: %Schema{
          type: :string,
          enum: ["minute", "hour", "day", "week", "month", "year"],
          description: "window size, default day"
        },
        from: %Schema{
          type: :string,
          format: :"date-time",
          description: "default 30 periods before to"
        },
        to: %Schema{type: :string, format: :"date-time", description: "exclusive, default now"},
        group_by: %Schema{
          type: :string,
          enum: ["key", "user", "alias", "model", "provider", "app"]
        }
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiSpendQueryOutput",
      type: :object,
      properties: %{
        period: %Schema{type: :string},
        timezone: %Schema{type: :string},
        rows: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              window_start: %Schema{type: :string, format: :"date-time"},
              group: %Schema{type: :string, nullable: true},
              requests: %Schema{type: :integer},
              tokens: %Schema{type: :integer},
              cost_micros: %Schema{type: :integer}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "ai_spend.query",
    summary: "Query AI spend over time",
    description: """
    AI proxy spend of the environment per period window (minute, hour, day (default), week, month or year,
    calendar-aligned in the project timezone) in [from, to): requests, tokens and cost_micros (micro-USD). group_by
    splits each window by key, user, alias, model (upstream model), provider or app; group is null for requests without
    one. from defaults to 30 periods before to (now). Minute periods cover at most one day. At most 10,000 rows,
    oldest window first. Use it to find what drives cost.
    """,
    permission: "ai:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/ai/spend"},
    risk: :read,
    toolset: :ai,
    core: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", period: "day", group_by: "model"},
        output: %{
          period: "day",
          timezone: "Europe/Rome",
          rows: [
            %{
              window_start: "2026-02-28T23:00:00Z",
              group: "claude-sonnet-5-5",
              requests: 120,
              tokens: 64_000,
              cost_micros: 410_000
            }
          ]
        },
        note: "daily cost per model in the project timezone"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    env_id = opts[:target].env_id
    period = Window.unit(input.period || "day")
    tz = Spend.tz(env_id)
    to = parse(input.to) || DateTime.utc_now()

    from = parse(input.from) || default_from(period, to, tz)

    with :ok <- check_window(input.period, period, from, to),
         {:ok, rows} <-
           Read.spend(
             env_id,
             %{period: period, tz: tz, from: from, to: to, group_by: @groups[input.group_by]},
             Keyword.take(opts, [:conn])
           ),
         do: {:ok, %{period: Atom.to_string(period), timezone: tz, rows: rows}}
  end

  # 30 periods back from the one holding `to`
  defp default_from(period, to, tz) do
    DateTime.from_unix!(
      Enum.reduce(1..30, Window.start(period, DateTime.to_unix(to), tz), fn _, s ->
        Window.prev(period, s, tz)
      end)
    )
  end

  defp check_window(unit, period, from, to) do
    cond do
      period == nil or (unit && unit not in @units) ->
        {:error, Error.new(:invalid_input, "period is not a window unit")}

      DateTime.compare(from, to) != :lt ->
        {:error, Error.new(:invalid_input, "from must be before to")}

      period == :minute and DateTime.diff(to, from) > @max_minutes * 60 ->
        {:error, Error.new(:invalid_input, "minute periods cover at most one day")}

      true ->
        :ok
    end
  end

  defp parse(nil), do: nil
  defp parse(%DateTime{} = d), do: d

  defp parse(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, d, _} -> d
      _ -> nil
    end
  end
end

defmodule Ket.Ops.AI.Spend.Cache do
  @moduledoc "Op `ai_spend.cache` (04 §8.5, owner item 3i): prompt-cache hits and savings per alias, provider or model."
  alias Ket.AI.Observe.Read
  alias Ket.Error
  alias OpenApiSpex.Schema

  @groups %{"alias" => :alias, "provider" => :provider, "model" => :model}
  @max_days 93

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiSpendCacheInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        group_by: %Schema{
          type: :string,
          enum: ["alias", "provider", "model"],
          description: "default provider"
        },
        from: %Schema{
          type: :string,
          format: :"date-time",
          description: "default 7 days before to"
        },
        to: %Schema{type: :string, format: :"date-time", description: "exclusive, default now"}
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiSpendCacheOutput",
      type: :object,
      properties: %{
        group_by: %Schema{type: :string},
        rows: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              group: %Schema{type: :string, nullable: true},
              requests: %Schema{type: :integer},
              cache_hits: %Schema{type: :integer, description: "requests that read the cache"},
              input_tokens: %Schema{type: :integer, description: "uncached input tokens"},
              cache_read_tokens: %Schema{type: :integer},
              cache_write_tokens: %Schema{type: :integer},
              savings_micros: %Schema{
                type: :integer,
                description: "what cache reads saved against the uncached input price"
              },
              cost_micros: %Schema{type: :integer}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "ai_spend.cache",
    summary: "Query AI prompt-cache hits and savings",
    description: """
    How well the provider prompt cache works for the environment's chat requests in [from, to) (default the last
    7 days, at most 93), grouped by alias, provider (default) or model, most expensive first (at most 200 groups):
    requests, cache_hits (requests that read the cache), uncached input, cache read and cache write tokens,
    savings_micros (micro-USD the reads saved against the uncached input price) and cost_micros. The hit ratio is
    cache_hits / requests; the token hit ratio cache_read / (input + cache_read + cache_write). Sticky routing
    keeps a conversation on its provider to raise both.
    """,
    permission: "ai:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/ai/spend/cache"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", group_by: "provider"},
        output: %{
          group_by: "provider",
          rows: [
            %{
              group: "prv_01h455vb4pex5vsknk084sn02q",
              requests: 1_200,
              cache_hits: 930,
              input_tokens: 410_000,
              cache_read_tokens: 2_900_000,
              cache_write_tokens: 120_000,
              savings_micros: 6_525_000,
              cost_micros: 3_100_000
            }
          ]
        },
        note: "cache reads per provider this week"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    to = parse(input.to) || DateTime.utc_now()
    from = parse(input.from) || DateTime.add(to, -7 * 86_400, :second)
    group = input.group_by || "provider"

    with :ok <- check(from, to),
         {:ok, rows} <-
           Read.cache(
             opts[:target].env_id,
             %{group_by: @groups[group], from: from, to: to},
             Keyword.take(opts, [:conn])
           ),
         do: {:ok, %{group_by: group, rows: rows}}
  end

  defp check(from, to) do
    cond do
      DateTime.compare(from, to) != :lt ->
        {:error, Error.new(:invalid_input, "from must be before to")}

      DateTime.diff(to, from) > @max_days * 86_400 ->
        {:error, Error.new(:invalid_input, "the range covers at most #{@max_days} days")}

      true ->
        :ok
    end
  end

  defp parse(nil), do: nil
  defp parse(%DateTime{} = d), do: d

  defp parse(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, d, _} -> d
      _ -> nil
    end
  end
end
