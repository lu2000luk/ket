defmodule Ket.Cloudflare.Crons do
  @moduledoc """
  Missed runs of Cron Triggers (28 §19 idea 9, #587), pure. The poller reads each tracked worker's schedules from
  Cloudflare, and every minute the runs Ket received: spans and logs with `faas.cron`, whichever path brought them
  (`Ket.Cloudflare.Events.cron_runs/3`).

  A run is missed when none arrived for an expected minute within a minute plus `KET_CLOUDFLARE_CRON_GRACE_S`. That
  is only said where the absence means something:

    * Ket has seen a run of that trigger before, so its runs do reach Ket;
    * one of the paths they came over has all of them: it is not sampled, at Cloudflare or in Ket;
    * the check itself ran: after a pause of 15 minutes or more it goes on from now.

  Cloudflare runs triggers in UTC and counts weekdays from 1 (Sunday) to 7. Expressions with `L`, `W` or `#`, or with
  both a day of the month and a weekday, are not checked.
  https://developers.cloudflare.com/workers/configuration/cron-triggers/
  """
  alias Oban.Cron.Expression

  @minute 60_000
  @day 86_400_000
  @pause_ms 15 * @minute
  # a run may be recorded a moment before its minute: clocks differ
  @early_ms 5_000
  # how long a missed run is still looked for: it may only have been late
  @late_ms 60 * @minute
  @max_missed 50

  @type state :: map()

  @doc "Cloudflare's expression as one Oban can walk, or `:error` when Ket does not check it."
  @spec parse(String.t()) :: {:ok, Expression.t()} | :error
  def parse(cron) do
    with [min, hour, day, month, weekday] <- cron |> String.upcase() |> String.split(),
         false <- cron =~ ~r/[LW#?]/i and not (cron =~ ~r/jul|wed/i),
         true <- day == "*" or weekday == "*",
         weekday = Regex.replace(~r/(?<![\/\d])([1-7])(?!\d)/, weekday, &shift/2),
         {:ok, expr} <- Expression.parse(Enum.join([min, hour, day, month, weekday], " ")) do
      {:ok, expr}
    else
      _ -> :error
    end
  end

  defp shift(_, n), do: to_string(String.to_integer(n) - 1)

  @doc """
  One minute's check of a worker: `state` is what `check/4` returned last (nil at first), `crons` its expressions,
  `runs` `[%{cron, ts, source}]` since `from/3`. `opts`: `now` (ms), `grace_ms`, `whole` (the sources that are not
  sampled). The new state: `cron => %{"paths", "checked", "last", "missed"}` (`paths`: the sources its runs came over).
  """
  @spec check(state() | nil, [String.t()], [map()], map()) :: state()
  def check(state, crons, runs, opts) do
    by = Enum.group_by(runs, & &1.cron)

    for cron <- crons, {:ok, expr} <- [parse(cron)], into: %{} do
      {cron, one((state || %{})[cron], expr, by[cron] || [], opts)}
    end
  end

  @doc "From when the runs are needed for the next `check/4` of these states."
  @spec from([state()], integer(), non_neg_integer()) :: integer()
  def from(states, now, grace_ms) do
    checked = for s <- states, {_, %{"checked" => at}} <- s, do: at
    oldest = now - @pause_ms - grace_ms - @minute
    from = checked |> Enum.min(fn -> oldest end) |> max(oldest)

    late =
      for s <- states, one <- s, {_, at} <- [late(Map.new([one]))], at > now - @late_ms, do: at

    Enum.min([from | late]) - @early_ms
  end

  defp one(old, expr, runs, opts) do
    old = old || %{"paths" => [], "last" => nil, "missed" => []}
    due = opts.now - opts.grace_ms - @minute
    checked = max(old["checked"] || due, due - @pause_ms)

    # judged by what was known before: the first run ever seen says nothing about the minutes before it
    # and once every path is sampled an earlier miss proves nothing either
    missed =
      if whole?(old, opts),
        do: old["missed"] ++ missed(expr, checked, due, runs, opts.grace_ms),
        else: []

    last =
      runs |> Enum.map(& &1.ts) |> Enum.concat(List.wrap(old["last"])) |> Enum.max(fn -> nil end)

    s = %{"last" => last, "missed" => missed}

    %{
      "paths" =>
        runs |> Enum.map(& &1.source) |> Enum.concat(old["paths"]) |> Enum.uniq() |> Enum.sort(),
      "checked" => due,
      "last" => last,
      # the newest one stays until a run comes: the next may be a month away
      "missed" =>
        missed
        |> Enum.filter(&(&1 > opts.now - @day or late(%{nil => s}) == {nil, &1}))
        |> Enum.take(-@max_missed)
    }
  end

  defp whole?(s, opts), do: Enum.any?(s["paths"], &(&1 in opts.whole))

  defp missed(expr, from, to, runs, grace_ms) do
    for e <- expected(expr, from, to),
        stop = min(e + @minute + grace_ms, next(expr, e)),
        not Enum.any?(runs, &(&1.ts >= e - @early_ms and &1.ts < stop - @early_ms)),
        do: e
  end

  # the minutes `expr` names in (from, to]
  defp expected(expr, from, to) do
    from
    |> Stream.iterate(&next(expr, &1))
    |> Stream.drop(1)
    |> Enum.take_while(&(&1 <= to))
  end

  defp next(expr, ms) do
    expr
    |> Expression.next_at(DateTime.from_unix!(div(ms, 1000)))
    |> DateTime.to_unix(:millisecond)
  end

  @doc "The last expected run of a worker that is missing still, `{cron, ms}`, or nil: a later run clears it."
  @spec late(state() | nil) :: {String.t(), integer()} | nil
  def late(nil), do: nil

  # shortcut: one late trigger is named, the first by its text; the view lists them all
  def late(state) do
    Enum.find_value(state, fn {cron, s} ->
      last = List.last(s["missed"])
      if last && last - @early_ms > (s["last"] || 0), do: {cron, last}
    end)
  end

  @doc "What the monitor and the Ops show of a worker's triggers: `crons` with the state of each that is checked."
  @spec view([String.t()], state() | nil, map()) :: [map()]
  def view(crons, state, opts) do
    for cron <- crons do
      s = (state || %{})[cron] || %{}

      %{
        "cron" => cron,
        "status" => status(parse(cron), s, opts),
        "last_run_at" => s["last"],
        "missed" => s["missed"] || []
      }
    end
  end

  defp status(:error, _s, _opts), do: "unsupported"

  defp status(_, %{"paths" => [_ | _]} = s, opts) do
    cond do
      not whole?(s, opts) -> "sampled"
      late(%{nil => s}) -> "missed"
      true -> "ok"
    end
  end

  defp status(_, _s, _opts), do: "waiting"
end
