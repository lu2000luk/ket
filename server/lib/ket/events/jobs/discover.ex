defmodule Ket.Events.Jobs.Discover do
  @moduledoc """
  Event and property discovery (02 §13), hourly on queue `default`:

    1. event names, first/last seen and 30-day volume per environment from the `event_hourly` rollup (bot traffic
       excluded, as the rollup is);
    2. property keys and their types from `distinctJSONPathsAndTypes(properties)` over the events of the last
       `lookback_s` (default 1 h), per environment, on a sample of at most `sample_rows` (100,000) rows, so a big
       environment costs one bounded scan (02 §13 risk);
    3. both summed per project (`Ket.Events.record_discovered/3`).

  ClickHouse types map to `number` (Int*, UInt*, Float*, Decimal*), `boolean`, `string`, `datetime` (Date*),
  `array`, `object` (anything else); a key seen with several of them is `mixed`. A key nested in an object is its
  dotted path (`plan.tier`), as ClickHouse names it.

  Options (`perform/1` args or `run/1`): `conn` (default `:batch`), `database` (default from `KET_CH_URL`),
  `lookback_s`, `sample_rows`. A ClickHouse failure fails the job (Oban retries; the next hour repeats anyway).
  """
  use Oban.Worker, queue: :default, max_attempts: 3, unique: [period: 3000]

  alias Ket.Tenancy

  @sample_rows 100_000

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"7 * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    opts =
      for {k, v} <- args, k in ~w(lookback_s sample_rows), do: {String.to_existing_atom(k), v}

    case run(opts) do
      {:ok, _} -> :ok
      {:error, _} = e -> e
    end
  end

  @doc "One discovery pass. `{:ok, %{project_id => %{events: n, properties: n}}}`."
  @spec run(keyword()) :: {:ok, map()} | {:error, term()}
  def run(opts \\ []) do
    conn = Keyword.get(opts, :conn, :batch)
    db = opts[:database] || database()

    with {:ok, events} <- events(conn, db),
         {:ok, props} <- properties(conn, db, opts) do
      projects = projects(Map.keys(events) ++ Map.keys(props))

      result =
        for {project_id, envs} <- Enum.group_by(Map.keys(projects), &projects[&1]), into: %{} do
          evs = envs |> Enum.map(&Map.get(events, &1, %{})) |> Enum.reduce(%{}, &merge_events/2)
          ps = envs |> Enum.map(&Map.get(props, &1, %{})) |> Enum.reduce(%{}, &merge_props/2)
          {project_id, Ket.Events.record_discovered(project_id, evs, ps)}
        end

      {:ok, result}
    end
  catch
    :exit, reason -> {:error, reason}
  end

  defp database do
    case Application.get_env(:ket, :boot, [])
         |> Keyword.get(:ch_url)
         |> then(&(&1 && URI.parse(&1).path)) do
      p when p in [nil, "", "/"] -> "ket"
      p -> String.trim_leading(p, "/")
    end
  end

  # env_id text => %{name => %{first_seen, last_seen, volume_30d}}
  defp events(conn, db) do
    sql = """
    SELECT toString(env_id), event, sum(count), min(hour), max(hour)
    FROM #{db}.event_hourly
    WHERE hour >= toStartOfHour(now('UTC')) - INTERVAL 30 DAY
    GROUP BY env_id, event
    LIMIT 1000000
    """

    with {:ok, %{rows: rows}} <-
           Ket.Analytics.query({sql, %{}}, conn: conn, settings: [readonly: 2]) do
      {:ok,
       Enum.reduce(rows, %{}, fn [env, name, n, first, last], acc ->
         d = %{first_seen: utc(first), last_seen: utc(last), volume_30d: n}
         Map.update(acc, env, %{name => d}, &Map.put(&1, name, d))
       end)}
    end
  end

  # env_id text => %{key => %{type, last_seen}}
  defp properties(conn, db, opts) do
    sql = """
    SELECT toString(env_id), distinctJSONPathsAndTypes(properties)
    FROM (
      SELECT env_id, properties FROM #{db}.events
      WHERE ts >= now64(3, 'UTC') - toIntervalSecond({lookback:UInt32})
      LIMIT {sample:UInt32} BY env_id
    )
    GROUP BY env_id
    """

    params = %{
      "lookback" => Keyword.get(opts, :lookback_s, 3600),
      "sample" => Keyword.get(opts, :sample_rows, @sample_rows)
    }

    with {:ok, %{rows: rows}} <-
           Ket.Analytics.query({sql, params}, conn: conn, settings: [readonly: 2]) do
      now = DateTime.utc_now()

      {:ok,
       for [env, paths] <- rows, into: %{} do
         {env, for({k, types} <- paths, into: %{}, do: {k, %{type: kind(types), last_seen: now}})}
       end}
    end
  end

  @doc false
  def kind(types) do
    case types |> Enum.map(&kind1/1) |> Enum.uniq() do
      [one] -> one
      _ -> "mixed"
    end
  end

  defp kind1(t) do
    cond do
      t =~ ~r/\A(Nullable\()?(U?Int|Float|Decimal)/ -> "number"
      t =~ ~r/\A(Nullable\()?Bool/ -> "boolean"
      t =~ ~r/\A(Nullable\()?(String|LowCardinality\(String|FixedString|UUID|IPv)/ -> "string"
      t =~ ~r/\A(Nullable\()?Date/ -> "datetime"
      String.starts_with?(t, "Array") -> "array"
      true -> "object"
    end
  end

  defp merge_events(m, acc) do
    Map.merge(acc, m, fn _, a, b ->
      %{
        first_seen: Enum.min([a.first_seen, b.first_seen], DateTime),
        last_seen: Enum.max([a.last_seen, b.last_seen], DateTime),
        volume_30d: a.volume_30d + b.volume_30d
      }
    end)
  end

  defp merge_props(m, acc),
    do:
      Map.merge(acc, m, fn _, a, b ->
        %{a | type: if(a.type == b.type, do: a.type, else: "mixed")}
      end)

  # env text uuid => project id of the live env
  defp projects(envs) do
    for uuid <- Enum.uniq(envs),
        {:ok, bin} <- [Ecto.UUID.dump(uuid)],
        env = Tenancy.get_environment(Ket.ID.encode("env", bin)),
        env != nil,
        into: %{},
        do: {uuid, env.project_id}
  end

  # `utc_datetime_usec` columns
  defp utc(%DateTime{} = t), do: %{t | microsecond: {elem(t.microsecond, 0), 6}}
  defp utc(%NaiveDateTime{} = t), do: t |> DateTime.from_naive!("Etc/UTC") |> utc()
end
