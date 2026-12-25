defmodule Ket.Integrations.Imports.Dedupe do
  @moduledoc """
  The `prefer_sdk` overlap mode (12 §9.4): a live import drops an imported event when a Ket SDK event
  (`events.source = 'sdk'`) of the same user (`distinct_id`: the app user id, else the anonymous id) and the same
  (mapped) name exists within 2 s. One bounded read per import batch over the batch's users, names and time span
  (`statement/5`, ClickHouse SQL that `Ket.Analytics` rewrites for DuckDB and Doris). When the read fails, every
  event is kept: a duplicate is better than a lost event.

  `stored/3` is the other overlap: what a polling import (#244) already wrote and reads again.
  """
  require Logger

  @window_ms 2_000
  @max_rows 100_000

  @doc """
  Drops the events a Ket SDK event matches: `{kept, dropped_count}`. `opts`: `conn` (default `:read`),
  `database` (default `Ket.Analytics.database/0`).
  """
  @spec drop(String.t(), [map()], keyword()) :: {[map()], non_neg_integer()}
  def drop(env_id, events, opts \\ [])
  def drop(_env_id, [], _opts), do: {[], 0}

  def drop(env_id, events, opts) do
    timed = for e <- events, do: {e, ts_ms(e["ts"])}

    known =
      for {e, t} <- timed,
          id <- [e["app_user_id"] || e["anonymous_id"]],
          is_integer(t) and is_binary(id),
          do: {e, id, t}

    with [_ | _] <- known,
         {:ok, env} <- env_uuid(env_id),
         {:ok, sdk} <- sdk_events(env, known, opts) do
      kept =
        for {e, t} <- timed,
            not sdk_twin?(e, t, sdk),
            do: e

      {kept, length(events) - length(kept)}
    else
      _ -> {events, 0}
    end
  end

  defp sdk_twin?(_e, nil, _sdk), do: false

  defp sdk_twin?(e, t, sdk) do
    id = e["app_user_id"] || e["anonymous_id"]
    Enum.any?(Map.get(sdk, {id, e["event"]}, []), &(abs(&1 - t) <= @window_ms))
  end

  defp sdk_events(env, known, opts) do
    ts = Enum.map(known, &elem(&1, 2))
    ids = known |> Enum.map(&elem(&1, 1)) |> Enum.uniq()
    names = known |> Enum.map(&elem(&1, 0)["event"]) |> Enum.uniq()
    from = DateTime.from_unix!(Enum.min(ts) - @window_ms, :millisecond)
    to = DateTime.from_unix!(Enum.max(ts) + @window_ms, :millisecond)
    db = Keyword.get_lazy(opts, :database, &Ket.Analytics.database/0)
    %{sql: sql, params: params} = statement({env, db}, ids, names, from, to)

    case Ket.Analytics.query({sql, params}, conn: Keyword.get(opts, :conn, :read)) do
      {:ok, %{rows: rows}} ->
        {:ok,
         Enum.group_by(rows, fn [id, name, _] -> {id, name} end, fn [_, _, at] -> at_ms(at) end)}

      {:error, reason} ->
        Logger.warning("import prefer_sdk dedupe read failed: #{inspect(reason)}")
        :error
    end
  catch
    :exit, _ ->
      Logger.warning("import prefer_sdk dedupe read failed: the analytics store is not running")
      :error
  end

  @doc """
  The SDK events of `ids` named one of `names` between `from` and `to` (`DateTime`s): `distinct_id`, `event`, `ts`.
  `{env_uuid, database}`.
  """
  @spec statement(
          {String.t(), String.t()},
          [String.t()],
          [String.t()],
          DateTime.t(),
          DateTime.t()
        ) ::
          %{sql: String.t(), params: map(), settings: list()}
  def statement({env, db}, ids, names, from, to) do
    sql = """
    SELECT distinct_id, event, ts FROM #{db}.events
    WHERE env_id = {env:UUID} AND source = 'sdk' AND distinct_id IN {ids:Array(String)}
      AND event IN {names:Array(String)} AND ts >= {from:DateTime64(3)} AND ts <= {to:DateTime64(3)}
    LIMIT #{@max_rows}
    """

    %{
      sql: sql,
      params: %{"env" => env, "ids" => ids, "names" => names, "from" => from, "to" => to},
      settings: []
    }
  end

  @doc """
  Which of `events` (`{uuid, ts}`) the env's `events` table already has: a set of uuids, read 1000 at a time over
  their time span. An error when a read fails: an empty answer would write the whole overlap again on every poll.
  """
  @spec stored(String.t(), [{String.t(), integer() | String.t()}], keyword()) ::
          {:ok, MapSet.t()} | {:error, String.t()}
  def stored(env_id, events, opts \\ []) do
    timed = for {u, ts} <- events, t = ts_ms(ts), is_integer(t), do: {u, t}

    case env_uuid(env_id) do
      {:ok, env} -> timed |> Enum.chunk_every(1000) |> stored_chunks(env, opts, MapSet.new())
      _ -> {:error, "#{env_id} is not an environment id"}
    end
  end

  defp stored_chunks([], _env, _opts, seen), do: {:ok, seen}

  defp stored_chunks([chunk | rest], env, opts, seen) do
    with {:ok, ids} <- stored_chunk(env, chunk, opts),
         do: stored_chunks(rest, env, opts, Enum.into(ids, seen))
  end

  defp stored_chunk(env, chunk, opts) do
    {lo, hi} = chunk |> Enum.map(&elem(&1, 1)) |> Enum.min_max()
    db = Keyword.get_lazy(opts, :database, &Ket.Analytics.database/0)
    at = &DateTime.from_unix!(&1, :millisecond)
    ids = Enum.map(chunk, &elem(&1, 0))
    %{sql: sql, params: params} = stored_statement({env, db}, ids, at.(lo), at.(hi))

    case Ket.Analytics.query({sql, params}, conn: Keyword.get(opts, :conn, :read)) do
      {:ok, %{rows: rows}} ->
        {:ok, Enum.map(rows, fn [u] -> u |> to_string() |> String.downcase() end)}

      {:error, reason} ->
        Logger.warning("import overlap read failed: #{inspect(reason)}")

        {:error,
         "the import waits: the analytics database did not answer which events are already stored; check that it " <>
           "is up and reachable"}
    end
  end

  @doc "The stored events with a uuid in `uuids` between `from` and `to` (`DateTime`s). `{env_uuid, database}`."
  @spec stored_statement({String.t(), String.t()}, [String.t()], DateTime.t(), DateTime.t()) ::
          %{sql: String.t(), params: map(), settings: list()}
  def stored_statement({env, db}, uuids, from, to) do
    sql = """
    SELECT DISTINCT toString(uuid) AS id FROM #{db}.events
    WHERE env_id = {env:UUID} AND uuid IN {uuids:Array(UUID)}
      AND ts >= {from:DateTime64(3)} AND ts <= {to:DateTime64(3)}
    """

    %{
      sql: sql,
      params: %{"env" => env, "uuids" => uuids, "from" => from, "to" => to},
      settings: []
    }
  end

  defp env_uuid(env_id) do
    with {:ok, bin} <- Ket.ID.decode(env_id, "env"), do: Ecto.UUID.load(bin)
  end

  defp ts_ms(ms) when is_integer(ms), do: ms

  defp ts_ms(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> DateTime.to_unix(dt, :millisecond)
      _ -> nil
    end
  end

  defp ts_ms(_), do: nil

  defp at_ms(%DateTime{} = d), do: DateTime.to_unix(d, :millisecond)
  defp at_ms(%NaiveDateTime{} = d), do: d |> DateTime.from_naive!("Etc/UTC") |> at_ms()
  defp at_ms(s) when is_binary(s), do: ts_ms(s) || ts_ms(s <> "Z") || 0
  defp at_ms(_), do: 0
end
