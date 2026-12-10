defmodule Ket.Krm.Retention do
  @moduledoc """
  Per-row retention of the KRM tables (26 §5.3, §12.2) from a monitor's resolved config: `retention.raw`, `1m`,
  `1h`, `1d` (durations) and `retention.metrics.<name>.<level>` per metric, in whole hours (`retention_h`). A raw
  retention of 0 (no raw storage, 26 §12.2) is kept for 1 hour: shortcut: the 1 m rollup reads raw rows, so they
  live one hour instead of only in the ingest node's memory; drop the rows in memory when that path exists.
  """

  alias Ket.Krm.Config

  @levels ~w(raw 1m 1h 1d)
  @res %{0 => "raw", 60 => "1m", 3600 => "1h", 86_400 => "1d"}
  @hour 3_600_000

  @type t :: %{default: %{String.t() => pos_integer()}, metrics: %{String.t() => map()}}

  @doc "The level name of a resolution in seconds (0 is raw)."
  @spec level(non_neg_integer()) :: String.t()
  def level(res), do: Map.fetch!(@res, res)

  @doc "Compiles the retention of a resolved monitor config (nil: the built-in defaults)."
  @spec compile(map() | nil) :: t()
  def compile(config) do
    defaults = Config.defaults()["retention"] || %{}
    r = Map.merge(defaults, (config || %{})["retention"] || %{})

    %{
      default: hours(r, defaults),
      metrics:
        Map.new(r["metrics"] || %{}, fn {name, m} ->
          {name, hours(Map.merge(r, m || %{}), defaults)}
        end)
    }
  end

  defp hours(r, defaults) do
    Map.new(@levels, fn l ->
      ms = Config.ms(r[l]) || Config.ms(defaults[l]) || 0
      {l, max(1, div(ms + @hour - 1, @hour))}
    end)
  end

  @doc "`retention_h` of `metric` at `level` (`raw`, `1m`, `1h`, `1d`)."
  @spec hours(t(), String.t(), String.t()) :: pos_integer()
  def hours(%{default: d, metrics: m}, metric, level),
    do: Map.get(m, metric, d) |> Map.fetch!(level)

  @doc "The longest retention of `metric` over every level (the series catalog keeps a series that long)."
  @spec longest(t(), String.t()) :: pos_integer()
  def longest(%{default: d, metrics: m}, metric),
    do: Map.get(m, metric, d) |> Map.values() |> Enum.max()
end
