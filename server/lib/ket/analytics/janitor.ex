defmodule Ket.Analytics.Janitor do
  @moduledoc """
  TTLs for analytics backends without native ones (11 §4.1, `native_ttl: false`): hourly on a `jobs` node
  (queue `ch_maint`), every table of `Ket.Analytics.Schema` with a `TTL` loses the rows that TTL has expired
  (`Ket.Analytics.Dialect.ttl_expired/1` renders the ClickHouse expression, saturation included), the insert
  tokens older than 7 days go, and the backend reclaims the space (`purge_physical/2`). ClickHouse expires rows
  itself at merge time, so on it this is a no-op; both mean "gone within about an hour".

  Deletes carry `ttl: true`, so a backend that expires some tables natively (Doris dynamic day partitions,
  `native_ttl: :partial`) skips them; the token table exists only on `insert_dedup: :token_table` backends.
  """
  use Oban.Worker, queue: :ch_maint, max_attempts: 3, unique: [period: 3_000]

  alias Ket.Analytics.Schema

  @token_days 7

  @doc "The crontab entry."
  def cron, do: {"23 * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    if Ket.Analytics.running?(), do: run(DateTime.utc_now()), else: :ok
  end

  @doc "Expires every TTL'd table as of `now`; `{:ok, tables}` (the tables it ran on). Options go to the deletes."
  @spec run(DateTime.t(), keyword) :: {:ok, [String.t()]} | {:error, term}
  def run(now, opts \\ []) do
    if Ket.Analytics.capabilities().native_ttl == true,
      do: {:ok, []},
      else: expire(now, opts)
  end

  defp expire(now, opts) do
    dialect = Ket.Analytics.dialect()

    tables =
      for t <- Schema.tables(),
          spec = Schema.table(t),
          spec.ttl != nil and not spec.cluster_only,
          do: {t, dialect.ttl_expired(spec.ttl)}

    cut = DateTime.add(now, -@token_days * 86_400, :second)
    tokens = {"ket_insert_tokens", "inserted_at < {now:DateTime64(3)}", cut}

    steps =
      for({t, pred} <- tables, do: {t, pred, now}) ++
        if(Ket.Analytics.capabilities().insert_dedup == :token_table, do: [tokens], else: [])

    Enum.reduce_while(steps, {:ok, []}, fn {t, pred, at}, {:ok, done} ->
      case Ket.Analytics.delete(t, {pred, %{"now" => at}}, Keyword.put(opts, :ttl, true)) do
        :ok -> {:cont, {:ok, [t | done]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, done} ->
        with :ok <- Ket.Analytics.purge_physical(:all, opts),
             do: {:ok, done |> Enum.reverse() |> List.delete("ket_insert_tokens")}

      error ->
        error
    end
  end
end
