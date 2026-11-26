defmodule Ket.Crashes.ReleaseHealth do
  @moduledoc """
  Release health (06 §2.7.4) from ClickHouse: per release over a day range, sessions, errored / abnormal / crashed
  sessions, users and crashed users, crash-free sessions (`1 - crashed / sessions`) and crash-free users, plus
  adoption (the release's share of the environment's sessions in the last 24 h).

  By default it reads the `release_health_daily` sketches (`uniq`, about 1-2 % error: `approximate: true`);
  `exact: true` reads `release_sessions` with `uniqExact` and is allowed for ranges of at most 7 days.
  """
  alias Ket.Error

  @ident ~r/\A[A-Za-z_][A-Za-z0-9_]{0,62}\z/
  @zero "00000000-0000-0000-0000-000000000000"
  @max_exact_days 7

  @doc """
  `params`: `from` / `to` (Dates, inclusive; default the last 7 days), `release`, `client_id`, `exact`, `limit`
  (releases, default 50, most sessions first). `opts`: `:conn`, `:database`.
  """
  @spec get(String.t(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def get(env_id, params, opts \\ []) do
    today = Date.utc_today()
    to = params[:to] || today
    from = params[:from] || Date.add(to, -6)
    exact? = params[:exact] == true

    with {:ok, env} <- env_uuid(env_id),
         {:ok, db} <- database(opts),
         :ok <- range(from, to, exact?),
         {:ok, client} <- client(params[:client_id]) do
      base = %{
        "env" => env,
        "from" => Date.to_iso8601(from),
        "to" => Date.to_iso8601(to),
        "limit" => min(params[:limit] || 50, 200)
      }

      {conds, p} =
        [
          {params[:release], "release = {release:String}", "release"},
          {client, "client_id = {client:UUID}", "client"}
        ]
        |> Enum.reject(fn {v, _, _} -> is_nil(v) end)
        |> Enum.reduce({[], base}, fn {v, c, n}, {cs, acc} -> {[c | cs], Map.put(acc, n, v)} end)

      sql = if exact?, do: exact_sql(db, conds), else: sketch_sql(db, conds)

      with {:ok, rows} <- query(opts, sql, p),
           {:ok, adoption} <- adoption(db, env, opts) do
        {:ok,
         %{
           from: from,
           to: to,
           approximate: not exact?,
           releases: Enum.map(rows, &row(&1, adoption))
         }}
      end
    end
  end

  defp range(from, to, exact?) do
    days = Date.diff(to, from)

    cond do
      days < 0 ->
        {:error, Error.new(:invalid_input, "from must not be after to")}

      days > 366 ->
        {:error, Error.new(:invalid_input, "the range is at most 366 days")}

      exact? and days >= @max_exact_days ->
        {:error, Error.new(:invalid_input, "exact is allowed for at most 7 days")}

      true ->
        :ok
    end
  end

  defp where(conds), do: Enum.join(["env_id = {env:UUID}" | conds], " AND ")

  defp sketch_sql(db, conds) do
    """
    SELECT release, uniqMerge(sessions), uniqMerge(errored), uniqMerge(abnormal), uniqMerge(crashed),
           uniqMerge(users), uniqMerge(crashed_users)
    FROM #{db}.release_health_daily
    WHERE #{where(conds)} AND day >= toDate({from:String}) AND day <= toDate({to:String})
    GROUP BY release ORDER BY 2 DESC, release LIMIT {limit:UInt32}
    """
  end

  defp exact_sql(db, conds) do
    user = "user_id != toUUID('#{@zero}')"

    """
    SELECT release, uniqExact(session_id), uniqExactIf(session_id, status IN ('errored', 'abnormal', 'crashed')),
           uniqExactIf(session_id, status = 'abnormal'), uniqExactIf(session_id, status = 'crashed'),
           uniqExactIf(user_id, #{user}), uniqExactIf(user_id, status = 'crashed' AND #{user})
    FROM #{db}.release_sessions
    WHERE #{where(conds)} AND toDate(ts) >= toDate({from:String}) AND toDate(ts) <= toDate({to:String})
    GROUP BY release ORDER BY 2 DESC, release LIMIT {limit:UInt32}
    """
  end

  # each release's share of the env's sessions in the last 24 h
  defp adoption(db, env, opts) do
    sql = """
    SELECT release, uniq(session_id) FROM #{db}.release_sessions
    WHERE env_id = {env:UUID} AND ts >= now64(3) - INTERVAL 1 DAY GROUP BY release
    """

    with {:ok, rows} <- query(opts, sql, %{"env" => env}) do
      total = rows |> Enum.map(&Enum.at(&1, 1)) |> Enum.sum()
      {:ok, Map.new(rows, fn [r, n] -> {r, if(total > 0, do: n / total, else: 0.0)} end)}
    end
  end

  defp row([release, sessions, errored, abnormal, crashed, users, crashed_users], adoption),
    do: %{
      release: release,
      sessions: sessions,
      errored_sessions: errored,
      abnormal_sessions: abnormal,
      crashed_sessions: crashed,
      users: users,
      crashed_users: crashed_users,
      crash_free_sessions: free(crashed, sessions),
      crash_free_users: free(crashed_users, users),
      adoption: Map.get(adoption, release, 0.0)
    }

  defp free(_bad, 0), do: nil
  defp free(bad, total), do: max(1.0 - bad / total, 0.0)

  defp client(nil), do: {:ok, nil}

  defp client(id) do
    case Ket.ID.decode(id, "cli") do
      {:ok, bin} -> {:ok, Ecto.UUID.load!(bin)}
      :error -> {:error, Error.new(:invalid_input, "client_id must be a cli_ id")}
    end
  end

  defp query(opts, sql, params) do
    case Ket.Analytics.query({sql, params}, conn: Keyword.get(opts, :conn, :read)) do
      {:ok, %{rows: rows}} -> {:ok, rows}
      {:error, e} -> {:error, Error.ch_unavailable(__MODULE__, e)}
    end
  catch
    :exit, e -> {:error, Error.ch_unavailable(__MODULE__, {:exit, e})}
  end

  defp env_uuid(env_id) do
    with {:ok, bin} <- Ket.ID.decode(env_id, "env"), {:ok, uuid} <- Ecto.UUID.load(bin) do
      {:ok, uuid}
    else
      _ -> {:error, Error.new(:invalid_id, "invalid environment id")}
    end
  end

  defp database(opts) do
    db = Keyword.get(opts, :database, "ket")
    if db =~ @ident, do: {:ok, db}, else: {:error, Error.new(:internal, "invalid database name")}
  end
end
