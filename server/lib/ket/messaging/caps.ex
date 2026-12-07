defmodule Ket.Messaging.Caps do
  @moduledoc """
  Frequency caps (05 §12.1): `check_and_reserve/6` is one call at the user's `Ket.Shard` owner, which serializes
  every operation on the user, so concurrent sends cannot both pass a cap. The state is the persisted shard field
  `:mc`: per `{channel, category}` the send times (ms) of the newest sends, at most the largest cap `max` (enough to
  decide every cap, the `"*"` channel caps included) and none older than a year; it flushes to the app DB with the
  shard's batched writes. As built: send times instead of the plan's day/hour bucket rings, exact for rolling and
  calendar windows alike.

  A reservation is the send time; `release/4` removes it when the provider send fails. The reply is `:ok`,
  `{:capped, retry_at_ms}` (the earliest time every violated cap allows another send) or an error from the shard.
  """
  alias Ket.Shard

  @year_ms 366 * 86_400_000

  @doc "Caps of `caps` that apply to a send on `channel` of `category`."
  @spec applicable([map()], String.t(), String.t()) :: [map()]
  def applicable(caps, channel, category),
    do: Enum.filter(caps, &(&1["category"] == category and &1["channel"] in ["*", channel]))

  @doc "Checks the caps and, when they allow, records a send at `now_ms`; `idem` makes a retried call safe."
  @spec check_and_reserve(String.t(), String.t(), String.t(), String.t(), [map()], keyword()) ::
          :ok | {:capped, integer()} | {:error, Ket.Error.t()}
  def check_and_reserve(env_id, user_id, channel, category, caps, opts \\ []) do
    case applicable(caps, channel, category) do
      [] ->
        :ok

      caps ->
        now = opts[:now_ms] || System.os_time(:millisecond)

        Shard.run(
          {env_id, user_id},
          {__MODULE__, :reserve, [channel, category, caps, now]},
          Keyword.take(opts, [:idem])
        )
    end
  end

  @doc """
  Whether the caps would allow one more send at `now_ms` without reserving it (in-app eligibility, 05 §11.6); a
  failed read allows nothing.
  """
  @spec allowed?(String.t(), String.t(), String.t(), String.t(), [map()], integer()) :: boolean()
  def allowed?(env_id, user_id, channel, category, caps, now_ms) do
    case applicable(caps, channel, category) do
      [] ->
        true

      caps ->
        Shard.read({env_id, user_id}, {__MODULE__, :check, [channel, category, caps, now_ms]}) ==
          true
    end
  end

  @doc false
  def check(state, channel, category, caps, now),
    do: {match?({:ok, _}, reserve(state, channel, category, caps, now)), state}

  @doc "Removes the reservation made at `at_ms` (a failed provider send)."
  @spec release(String.t(), String.t(), String.t(), String.t(), integer()) :: :ok
  def release(env_id, user_id, channel, category, at_ms) do
    Shard.run({env_id, user_id}, {__MODULE__, :unreserve, [channel, category, at_ms]})
    :ok
  end

  # --- owner ops (`Ket.Shard.run/3`) ------------------------------------------------------------------------------

  @doc false
  def reserve(state, channel, category, caps, now) do
    mc = Map.get(state, :mc, %{})

    blocked =
      for cap <- caps,
          times = times(mc, cap["channel"], category),
          {start, ends} = window(cap, now),
          inside = Enum.filter(times, &(&1 >= start)),
          length(inside) >= cap["max"],
          do: retry_at(cap, inside, ends)

    case blocked do
      [] ->
        keep = caps |> Enum.map(& &1["max"]) |> Enum.max()
        key = {channel, category}

        list =
          [now | Map.get(mc, key, [])] |> Enum.filter(&(&1 > now - @year_ms)) |> Enum.take(keep)

        {:ok, Map.put(state, :mc, Map.put(mc, key, list))}

      at ->
        {{:capped, Enum.max(at)}, state}
    end
  end

  @doc false
  def unreserve(state, channel, category, at) do
    mc = Map.get(state, :mc, %{})
    {:ok, Map.put(state, :mc, Map.update(mc, {channel, category}, [], &List.delete(&1, at)))}
  end

  defp times(mc, "*", category),
    do: for({{_, ^category}, ts} <- mc, t <- ts, do: t) |> Enum.sort(:desc)

  defp times(mc, channel, category), do: Map.get(mc, {channel, category}, [])

  # a rolling cap frees up when its `max`-th newest send leaves the window; a calendar cap at the next window
  defp retry_at(%{"per_ms" => per, "max" => max}, inside, _ends) when is_integer(per),
    do: Enum.at(Enum.sort(inside, :desc), max - 1) + per

  defp retry_at(_cap, _inside, ends), do: ends

  defp window(%{"per_ms" => per}, now) when is_integer(per), do: {now - per, nil}

  defp window(%{"window" => w}, now) do
    t = DateTime.from_unix!(now, :millisecond)
    {start, next} = bounds(w, t)
    {DateTime.to_unix(start, :millisecond), DateTime.to_unix(next, :millisecond)}
  end

  defp bounds("minute", t), do: span(%{t | second: 0, microsecond: {0, 6}}, 60)
  defp bounds("hour", t), do: span(%{t | minute: 0, second: 0, microsecond: {0, 6}}, 3_600)
  defp bounds("day", t), do: day(DateTime.to_date(t), 1)

  defp bounds("week", t) do
    d = DateTime.to_date(t)
    day(Date.add(d, 1 - Date.day_of_week(d)), 7)
  end

  defp bounds("month", t) do
    first = Date.beginning_of_month(DateTime.to_date(t))
    {midnight(first), midnight(Date.add(Date.end_of_month(first), 1))}
  end

  defp bounds("year", t),
    do: {midnight(Date.new!(t.year, 1, 1)), midnight(Date.new!(t.year + 1, 1, 1))}

  defp span(start, s), do: {start, DateTime.add(start, s, :second)}
  defp day(date, n), do: {midnight(date), midnight(Date.add(date, n))}
  defp midnight(date), do: DateTime.new!(date, ~T[00:00:00.000000], "Etc/UTC")
end
