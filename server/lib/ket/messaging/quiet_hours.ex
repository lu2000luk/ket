defmodule Ket.Messaging.QuietHours do
  @moduledoc """
  Quiet hours (05 §12.2): a send on a channel listed in the env's `quiet_hours.channels` during the user's local
  `[from, to)` (a window may cross midnight) waits until `to`, plus 0–10 minutes of jitter so the morning is not a
  burst. The zone is the profile's `$timezone` (IANA), else `fallback_tz`, else UTC. Local times that do not exist
  (a DST gap) move to the first valid instant.
  """

  @jitter_s 600

  @doc "Whether `tz` is a known IANA zone."
  @spec zone?(term()) :: boolean()
  def zone?(tz) when is_binary(tz), do: match?({:ok, _}, DateTime.now(tz))
  def zone?(_), do: false

  @doc """
  `:now` when `channel` may send at `now` (UTC), else `{:later, utc}` (jitter included unless `jitter: false`).
  `quiet` is the env's `quiet_hours` setting, `tz` the user's zone or nil.
  """
  @spec next_allowed(DateTime.t(), map(), String.t(), String.t() | nil, keyword()) ::
          :now | {:later, DateTime.t()}
  def next_allowed(now, quiet, channel, tz, opts \\ []) do
    zone = Enum.find([tz, quiet["fallback_tz"]], &zone?/1) || "Etc/UTC"

    with true <- channel in (quiet["channels"] || []),
         {:ok, from} <- parse(quiet["from"]),
         {:ok, to} <- parse(quiet["to"]),
         true <- from != to,
         local = DateTime.shift_zone!(now, zone),
         t = DateTime.to_time(local),
         true <- quiet?(t, from, to) do
      date = DateTime.to_date(local)
      date = if Time.compare(t, to) == :lt, do: date, else: Date.add(date, 1)
      at = date |> at(to, zone) |> DateTime.shift_zone!("Etc/UTC")
      jitter = if opts[:jitter] == false, do: 0, else: :rand.uniform(@jitter_s + 1) - 1
      {:later, DateTime.add(at, jitter, :second)}
    else
      _ -> :now
    end
  end

  defp quiet?(t, from, to) do
    if Time.compare(from, to) == :lt,
      do: Time.compare(t, from) != :lt and Time.compare(t, to) == :lt,
      else: Time.compare(t, from) != :lt or Time.compare(t, to) == :lt
  end

  defp at(date, time, zone) do
    case DateTime.new(date, time, zone) do
      {:ok, dt} -> dt
      {:ambiguous, first, _} -> first
      {:gap, _, after_gap} -> after_gap
    end
  end

  defp parse(<<h::binary-2, ":", m::binary-2>>), do: Time.from_iso8601("#{h}:#{m}:00")
  defp parse(_), do: :error
end
