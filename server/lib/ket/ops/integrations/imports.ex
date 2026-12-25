defmodule Ket.Ops.ImportedMetrics.Query do
  @moduledoc "Op `imported_metrics.query` (12 §8, §9.3): the numbers Cap, Uptime Kuma and later imports keep."
  alias Ket.{Error, Integrations}
  alias Ket.Integrations.Imports.Aggregates
  alias Ket.Query.Range
  alias OpenApiSpex.Schema

  @groups Aggregates.groups()
  @max_days 400

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ImportedMetricsQueryInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        metrics: %Schema{
          type: :array,
          minItems: 1,
          maxItems: 8,
          items: %Schema{type: :string, enum: Aggregates.metrics()},
          description: Aggregates.describe()
        },
        date_range: %Schema{
          type: :object,
          properties: %{
            from: %Schema{
              type: :string,
              description: "relative (`-24h`, `-30d`), a date or an ISO instant; default -7d"
            },
            to: %Schema{type: :string, description: "same forms; default now"}
          },
          additionalProperties: false,
          description: "the bucket that `from` falls in counts whole"
        },
        interval: %Schema{
          type: :string,
          enum: Aggregates.intervals(),
          description: "also return one point per UTC interval"
        },
        group_by: %Schema{
          type: :array,
          maxItems: 2,
          items: %Schema{type: :string, enum: Aggregates.groups()},
          description: "one series per value of these dimensions"
        },
        filters: %Schema{
          type: :object,
          properties:
            Map.new(Aggregates.groups(), fn g ->
              {String.to_atom(g),
               %Schema{
                 type: :array,
                 maxItems: 200,
                 items: %Schema{type: :string, maxLength: 200},
                 description:
                   if(g == "integration",
                     do: "integration ids or names",
                     else: "only these values of #{g}"
                   )
               }}
            end),
          additionalProperties: false
        },
        limit: %Schema{
          type: :integer,
          minimum: 1,
          maximum: 500,
          description: "series per metric, the largest first (default 50)"
        }
      },
      required: [:env_id, :metrics],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ImportedMetricsQueryOutput",
      type: :object,
      properties: %{
        from: %Schema{type: :string, format: :"date-time", description: "start of the range"},
        to: %Schema{type: :string, format: :"date-time", description: "end of the range"},
        series: %Schema{
          type: :array,
          description: "by metric in the asked order, the largest value first",
          items: %Schema{
            type: :object,
            properties: %{
              metric: %Schema{type: :string, description: "the metric's key"},
              unit: %Schema{
                type: :string,
                enum: ["count", "ratio", "ms"],
                description: "unit of the values"
              },
              labels: %Schema{
                type: :object,
                additionalProperties: %Schema{type: :string},
                description: "the group_by values"
              },
              value: %Schema{
                type: :number,
                description: "over the range: counts summed, averages and ratios computed anew"
              },
              points: %Schema{
                type: :array,
                description:
                  "with interval: `[start in unix ms, value]`, buckets without data left out",
                items: %Schema{type: :array, items: %Schema{type: :number}}
              }
            }
          }
        },
        names: %Schema{
          type: :object,
          additionalProperties: %Schema{
            type: :object,
            additionalProperties: %Schema{type: :string}
          },
          description:
            "display names by dimension: `{site_key: {key: name}, monitor: {id: name}, integration: {id: name}}`"
        },
        truncated: %Schema{type: :boolean, description: "a metric had more series than limit"}
      },
      required: [:from, :to, :series, :names, :truncated]
    })
  end

  use Ket.Op,
    name: "imported_metrics.query",
    summary: "Query imported metrics",
    description: """
    Reads the counts and averages that integrations import from other tools (never per user): Cap challenge
    statistics (cap.*, kinds cap) and Uptime Kuma check history (uptime.*, kind uptime_kuma). Several metrics in one
    call, over a date range, optionally per interval and grouped by site_key, country, monitor or integration. A
    metric without data has no series. Alert rules read the same numbers through import.value and
    import.cap.failed_ratio.
    """,
    permission: "insights:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/imported-metrics/query"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          metrics: ["cap.challenges", "cap.solve_rate"],
          date_range: %{from: "-7d"},
          interval: "day",
          group_by: ["site_key"]
        },
        output: %{
          from: "2026-12-15T10:20:00.000Z",
          to: "2026-12-22T10:20:00.000Z",
          series: [
            %{
              metric: "cap.challenges",
              unit: "count",
              labels: %{"site_key" => "d9256640cb53"},
              value: 1500.0,
              points: [[1_797_724_800_000, 700.0], [1_797_811_200_000, 800.0]]
            },
            %{
              metric: "cap.solve_rate",
              unit: "ratio",
              labels: %{"site_key" => "d9256640cb53"},
              value: 0.96,
              points: [[1_797_724_800_000, 0.95], [1_797_811_200_000, 0.97]]
            }
          ],
          names: %{"site_key" => %{"d9256640cb53" => "Sign-up form"}},
          truncated: false
        },
        note: "challenges and solve rate per site key and day"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    t = opts[:target]
    range = input.date_range || %{}
    limit = input.limit || 50
    now = DateTime.utc_now()

    installs =
      for %{row: i} <- Integrations.list(t),
          do: %{id: i.id, name: i.name, cursor: i.cursor || %{}}

    with {:ok, from} <- side(range[:from] || "-7d", :from, now),
         {:ok, to} <- side(range[:to], :to, now),
         :ok <- span(from, to),
         {:ok, series} <-
           Aggregates.query(t.env_id, Enum.uniq(input.metrics), {from, to},
             interval: input.interval,
             group_by: Enum.uniq(input.group_by || []),
             filters: filters(input.filters, installs)
           ) do
      by = Enum.group_by(series, & &1.metric)
      shown = input.metrics |> Enum.uniq() |> Enum.flat_map(&Enum.take(by[&1] || [], limit))

      {:ok,
       %{
         from: from,
         to: to,
         series: Enum.map(shown, &view(&1, input.interval)),
         names: names(installs, input.group_by || []),
         truncated: length(series) > length(shown)
       }}
    end
  end

  defp view(s, interval),
    do: %{
      metric: s.metric,
      unit: Aggregates.unit(s.metric),
      labels: s.labels,
      value: s.value,
      points: if(interval, do: Enum.map(s.points, &Tuple.to_list/1), else: [])
    }

  defp side(value, which, now) do
    case Range.parse(value) do
      {:ok, spec} ->
        {:ok, Range.approx(spec, which, now)}

      :error ->
        bad(
          "date_range.#{which} #{inspect(value)} is not a relative time (-7d), a date or an instant"
        )
    end
  end

  defp span(from, to) do
    cond do
      DateTime.compare(from, to) != :lt ->
        bad("date_range.from is not before date_range.to")

      DateTime.diff(to, from, :day) > @max_days ->
        bad("date_range is longer than #{@max_days} days")

      true ->
        :ok
    end
  end

  defp bad(m), do: {:error, Error.new(:invalid_input, m)}

  defp filters(nil, _installs), do: %{}

  defp filters(given, installs) do
    for {k, [_ | _] = vs} <- given, g = to_string(k), g in @groups, into: %{} do
      {g, if(g == "integration", do: Enum.map(vs, &install_id(&1, installs)), else: vs)}
    end
  end

  defp install_id(ref, installs),
    do: Enum.find_value(installs, ref, &if(&1.name == ref, do: &1.id))

  # what each install last called its site keys and monitors
  defp names(installs, group_by) do
    for g <- group_by, g != "country", into: %{} do
      {g,
       if(g == "integration",
         do: Map.new(installs, &{&1.id, &1.name}),
         else:
           installs
           |> Enum.map(&(get_in(&1.cursor, ["names", g]) || %{}))
           |> Enum.reduce(%{}, &Map.merge/2)
       )}
    end
  end
end

defmodule Ket.Ops.Cap.Verify do
  @moduledoc "Op `cap.verify` (12 §8): one Cap token checked against the site's own Cap server."
  alias Ket.{Error, Integrations}
  alias Ket.Integrations.Kinds.Cap
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CapVerifyInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        integration: %Schema{
          type: :string,
          maxLength: 200,
          description: "name or id of a `cap` integration"
        },
        token: %Schema{
          type: :string,
          maxLength: 4096,
          description: "the visitor's token (the widget's `cap-token` field)"
        }
      },
      required: [:env_id, :integration, :token],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CapVerifyOutput",
      type: :object,
      properties: %{
        success: %Schema{type: :boolean, description: "Cap accepted the token"},
        error: %Schema{
          type: :string,
          nullable: true,
          description: "why not: `Token expired`, `Token not found` (used before or made up) ..."
        },
        unavailable: %Schema{
          type: :boolean,
          description:
            "the Cap server gave no usable answer, so the token was not judged: the caller decides"
        },
        action: %Schema{
          type: :string,
          nullable: true,
          description: "the action the widget was solved for, when it names one"
        },
        risk_flags: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "Cap's risk flags of the visitor, when it sends them"
        },
        behavior: %Schema{
          type: :object,
          nullable: true,
          additionalProperties: true,
          description: "Cap's behaviour analysis, when it sends one"
        }
      },
      required: [:success, :error, :unavailable, :action, :risk_flags, :behavior]
    })
  end

  use Ket.Op,
    name: "cap.verify",
    summary: "Check a Cap token",
    description: """
    Checks a visitor's Cap token (proof-of-work CAPTCHA) with the Cap server of a cap integration, using the site key
    secret stored there. A token is single use: a second check of the same one fails. success is true only when Cap
    accepted it; a refused token is success false with Cap's reason, and unavailable true means the Cap server did not
    answer. Scripts call it as ket.utils.cap.verify(integration, token), for example to refuse an AI request without a
    solved challenge. Nothing is stored.
    """,
    permission: "integrations:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/cap/verify"},
    risk: :read,
    toolset: :integrations,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          integration: "cap",
          token: "d9256640cb53:1f0c9d2e7a41:9b8d3f6c2e5a7104"
        },
        output: %{
          success: false,
          error: "Token expired",
          unavailable: false,
          action: nil,
          risk_flags: [],
          behavior: nil
        },
        note: "a token that is too old"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, inst} <- Integrations.resolve(opts[:target], input.integration),
         :ok <- cap(inst),
         {:ok, r} <- checked(Integrations.guarded(inst, fn -> Cap.verify(inst, input.token) end)) do
      {:ok,
       Map.merge(
         %{error: nil, unavailable: false, action: nil, risk_flags: [], behavior: nil},
         r
       )}
    end
  end

  defp cap(%{kind: "cap"} = inst) do
    if "token_verification" in (inst.provides || []),
      do: :ok,
      else:
        invalid(
          "integration #{inst.name} does not provide token_verification: turn it on in its settings"
        )
  end

  defp cap(inst), do: invalid("integration #{inst.name} is of kind #{inst.kind}, not cap")

  defp checked({:ok, r}), do: {:ok, r}
  defp checked({:error, m}), do: invalid(m)

  defp invalid(m), do: {:error, Error.new(:invalid_input, m)}
end
