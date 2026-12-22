defmodule Ket.Integrations.Imports.Aggregates do
  @moduledoc """
  The writer of `imported_aggregates` (12 §9.3): numbers of tools that have no raw events to give (Plausible, Matomo
  without its Visits Log). A bucket read again replaces its earlier value by version.

  A row is `%{metric, at, seconds, dims, value}`. The web metrics every source writes, so `Ket.Insights` reads them
  all the same way:

    * `visitors`, `visits`, `pageviews`, `bounces`, `duration_s` (the summed visit length) and `events` (goals), per
      hour: `at` is the UTC instant of the hour;
    * the same with `_day` (`visitors_day`, ...) per day of the site's own calendar: `at` is that date at 00:00 UTC.
      Hours and days need their own names: `bucket_seconds` is not part of the table's key.

  `dims` has at most one dimension: `page`, `hostname`, `goal`, `entry_page`, `exit_page`, `source`, `channel`,
  `utm_source`, `utm_medium`, `utm_campaign`, `utm_content`, `utm_term`, `device`, `browser`, `os`, `country`
  (ISO 3166-1 alpha-2), `region`, `city` (both with `within`: the country), empty for the totals. A rate is stored as
  its parts (`bounces`, `duration_s`), so any range adds up.

  shortcut: a value a source stops reporting for a re-read bucket stays (numbers of a past hour only grow); delete
  the window's older versions as `Ket.AdSpend.Store` does if a source starts to take values back.
  """
  alias Ket.Analytics
  alias Ket.Integrations.Imports

  @table "imported_aggregates"
  @columns ~w(env_id integration_id source metric bucket_start bucket_seconds dims value version)
  @types [
    "UUID",
    "String",
    "LowCardinality(String)",
    "LowCardinality(String)",
    "DateTime64(3, 'UTC')",
    "UInt32",
    "String",
    "Float64",
    "UInt64"
  ]

  @type row :: %{
          metric: String.t(),
          at: DateTime.t(),
          seconds: pos_integer(),
          dims: %{optional(String.t()) => String.t()},
          value: number()
        }

  @doc "Writes `rows` of install `inst`; values of the same metric, bucket and dims are added up first."
  @spec write(Ket.Integrations.Kind.install(), [row()]) ::
          {:ok, non_neg_integer()} | {:error, String.t()}
  def write(inst, rows) do
    with {:ok, env_id} <- Imports.env_id(inst),
         {:ok, env} <- Ket.ID.decode(env_id, "env") do
      version = System.os_time(:microsecond)

      rows
      |> Enum.reduce(%{}, fn r, acc ->
        Map.update(acc, {r.metric, r.at, r.seconds, dims(r.dims)}, r.value, &(&1 + r.value))
      end)
      |> Enum.map(fn {{metric, at, seconds, dims}, value} ->
        [env, inst.id, "import:" <> inst.kind, metric, at, seconds, dims, value * 1.0, version]
      end)
      |> insert()
    end
  end

  defp insert(rows) do
    rows
    |> Enum.chunk_every(10_000)
    |> Enum.reduce_while({:ok, length(rows)}, fn chunk, ok ->
      case Analytics.insert(@table, chunk, columns: @columns, types: @types, conn: :write) do
        :ok -> {:cont, ok}
        {:error, _} -> {:halt, {:error, "the analytics database refused the imported numbers"}}
      end
    end)
  end

  @doc "The canonical JSON of `dims` (keys sorted, `{}` for none): part of the table's key."
  @spec dims(map()) :: String.t()
  def dims(dims) do
    body =
      dims
      |> Enum.sort()
      |> Enum.map_join(",", fn {k, v} -> Jason.encode!(k) <> ":" <> Jason.encode!(v) end)

    "{" <> body <> "}"
  end
end
