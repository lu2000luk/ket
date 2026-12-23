defmodule Ket.Cloudflare.Events do
  @moduledoc """
  Worker exceptions and security events counted from what Cloudflare delivered to Ket (28 §15.2, §15.4), for the alert
  metrics (`Ket.AlertRules.Cloudflare`) and the poller's `security` stream. No Cloudflare call.

  - **Exceptions** arrive on up to four paths: a span whose `cloudflare.outcome` is `exception`, the invocation log of
    the OTLP export, a Logpush `workers_trace_events` batch and a Tail Worker (`event_name = 'exception'` rows). A
    worker may use several at once, so its count is the largest of its paths, not their sum.
  - **Security events** are the rows of a Logpush `firewall_events` job (`event_name = 'cloudflare.firewall_events'`).

  The statements are in the ClickHouse forms the DuckDB and Doris rewrites take; `exception_statements/3` and
  `security_statement/3` are what the goldens record.
  """
  alias Ket.Analytics
  alias Ket.Otel.Read

  @limit 10_000

  @doc """
  Exceptions per script of `env_id` in `{from, to}` (ms): `{:ok, %{script => count}}`. `opts`: `conn`, `database`.
  """
  @spec exceptions(String.t(), {integer(), integer()}, keyword()) ::
          {:ok, %{String.t() => non_neg_integer()}} | {:error, term()}
  def exceptions(env_id, range, opts \\ []) do
    uuid(env_id)
    |> exception_statements(range, opts)
    |> Enum.reduce_while({:ok, []}, fn stmt, {:ok, acc} ->
      case Read.run(opts, stmt) do
        {:ok, rows} -> {:cont, {:ok, acc ++ rows}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, rows} -> {:ok, largest(rows)}
      error -> error
    end
  end

  # per script the largest path; a script without a name in the row is its service
  defp largest(rows) do
    rows
    |> Enum.group_by(fn [path, script, service, _n] ->
      {path, if(script in [nil, ""], do: service, else: script)}
    end)
    |> Enum.reduce(%{}, fn {{_path, script}, rows}, acc ->
      n = rows |> Enum.map(&int(List.last(&1))) |> Enum.sum()
      Map.update(acc, script, n, &max(&1, n))
    end)
  end

  @doc """
  Security events of `env_id` in `{from, to}` (ms) per minute, zone, action and source:
  `{:ok, [%{minute, zone, action, source, count}]}` (`minute`: minutes since 1970). `opts`: `conn`, `database`.
  """
  @spec security(String.t(), {integer(), integer()}, keyword()) ::
          {:ok, [map()]} | {:error, term()}
  def security(env_id, range, opts \\ []) do
    with {:ok, rows} <- Read.run(opts, security_statement(uuid(env_id), range, opts)) do
      {:ok,
       for [minute, zone, action, source, n] <- rows do
         %{
           minute: int(minute),
           zone: to_string(zone),
           action: to_string(action),
           source: to_string(source),
           count: int(n)
         }
       end}
    end
  end

  @doc false
  def exception_statements(env, range, opts) do
    script = attr("cloudflare.script_name")

    [
      """
      SELECT 'spans' AS path, #{script} AS script, service_name, count() AS n
      FROM #{db(opts)}.otel_spans
      WHERE #{where()}
        AND source = 'cloudflare' AND #{attr("cloudflare.outcome")} = 'exception'
      GROUP BY script, service_name
      LIMIT #{@limit}
      """,
      """
      SELECT toString(source) AS path, #{script} AS script, service_name, count() AS n
      FROM #{db(opts)}.otel_logs
      WHERE #{where()}
        AND ((source IN ('cloudflare:logpush', 'cloudflare:tail') AND event_name = 'exception')
          OR (source = 'cloudflare' AND #{attr("$cloudflare.$metadata.type")} = 'cf-worker-event'
            AND #{attr("cloudflare.outcome")} = 'exception'))
      GROUP BY path, script, service_name
      LIMIT #{@limit}
      """
    ]
    |> Enum.map(&%{sql: &1, params: params(env, range), settings: []})
  end

  @doc false
  def security_statement(env, range, opts) do
    sql = """
    SELECT intDiv(toUnixTimestamp64Milli(ts), 60000) AS minute, #{attr("cloudflare.ZoneName")} AS zone,
      #{attr("cloudflare.Action")} AS action, #{attr("cloudflare.Source")} AS rule_source, count() AS n
    FROM #{db(opts)}.otel_logs
    WHERE #{where()}
      AND source = 'cloudflare:logpush' AND event_name = 'cloudflare.firewall_events'
    GROUP BY minute, zone, action, rule_source
    ORDER BY minute, zone, action, rule_source
    LIMIT #{@limit}
    """

    %{sql: sql, params: params(env, range), settings: []}
  end

  defp where,
    do:
      "env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') " <>
        "AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')"

  defp params(env, {from, to}), do: %{"env" => env, "from" => from, "to" => to}
  defp attr(key), do: Analytics.dialect().json_text("attrs", [key])
  defp db(opts), do: Keyword.get_lazy(opts, :database, &Analytics.database/0)

  defp uuid(env_id) do
    {:ok, bin} = Ket.ID.decode(env_id, "env")
    Ecto.UUID.cast!(bin)
  end

  defp int(n) when is_integer(n), do: n
  defp int(n) when is_float(n), do: round(n)
  defp int(n) when is_binary(n), do: String.to_integer(n)
end
