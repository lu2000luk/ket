defmodule Ket.Backups.Retention do
  @moduledoc """
  Grandfather-father-son retention over the successful backups of one plan (13 §7.3): keep the newest `keep_last`,
  plus the newest backup of each of the `daily` most recent days that have one, of the `weekly` most recent ISO
  weeks, the `monthly` most recent months and the `yearly` most recent years (a backup may satisfy several). Days,
  weeks, months and years are counted in the plan's time zone, over days that have a backup (as restic does), so a
  plan that stopped running keeps its history instead of ageing it out.
  """

  @defaults %{"keep_last" => 3, "daily" => 7, "weekly" => 4, "monthly" => 6, "yearly" => 0}
  @keys Map.keys(@defaults)

  @doc "The default retention."
  @spec defaults() :: map()
  def defaults, do: @defaults

  @doc "Checks a retention map: known keys, integers 0..1000, at least one backup kept."
  @spec normalize(term()) :: {:ok, map()} | {:error, String.t()}
  def normalize(nil), do: {:ok, @defaults}

  def normalize(r) when is_map(r) do
    r = Map.new(r, fn {k, v} -> {to_string(k), v} end)
    merged = Map.merge(@defaults, Map.take(r, @keys))

    cond do
      Map.keys(r) -- (@keys ++ ["include_manual"]) != [] ->
        {:error, "retention takes #{Enum.join(@keys, ", ")} and include_manual"}

      Enum.any?(@keys, &(not (is_integer(merged[&1]) and merged[&1] in 0..1000))) ->
        {:error, "retention counts are integers 0..1000"}

      Enum.all?(@keys, &(merged[&1] == 0)) ->
        {:error, "retention must keep at least one backup"}

      true ->
        {:ok, Map.put(merged, "include_manual", r["include_manual"] == true)}
    end
  end

  def normalize(_), do: {:error, "retention is an object"}

  @doc """
  The ids to keep among `backups` (`[%{id, at}]`, `at` a UTC `DateTime`, any order) under `retention` in time zone
  `tz`. Everything else expires.
  """
  @spec keep([map()], map(), String.t()) :: MapSet.t()
  def keep(backups, retention, tz \\ "Etc/UTC") do
    r = Map.merge(@defaults, retention || %{})

    sorted =
      backups
      |> Enum.map(&{&1, local(&1.at, tz)})
      |> Enum.sort_by(&elem(&1, 1), {:desc, NaiveDateTime})

    last = sorted |> Enum.take(r["keep_last"]) |> Enum.map(&elem(&1, 0).id)

    buckets = [
      {r["daily"], &NaiveDateTime.to_date/1},
      {r["weekly"],
       &(&1 |> NaiveDateTime.to_date() |> Date.to_erl() |> :calendar.iso_week_number())},
      {r["monthly"], &{&1.year, &1.month}},
      {r["yearly"], & &1.year}
    ]

    for(
      {n, bucket} <- buckets,
      id <- newest_per(sorted, bucket, n),
      into: MapSet.new(last),
      do: id
    )
  end

  # the newest backup of each of the `n` most recent buckets (sorted is newest first)
  defp newest_per(_sorted, _bucket, 0), do: []

  defp newest_per(sorted, bucket, n) do
    sorted
    |> Enum.uniq_by(fn {_b, at} -> bucket.(at) end)
    |> Enum.take(n)
    |> Enum.map(&elem(&1, 0).id)
  end

  defp local(%DateTime{} = at, tz) do
    case DateTime.shift_zone(at, tz) do
      {:ok, dt} -> DateTime.to_naive(dt)
      _ -> DateTime.to_naive(at)
    end
  end
end
