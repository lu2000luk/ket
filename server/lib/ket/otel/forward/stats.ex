defmodule Ket.Otel.Forward.Stats do
  @moduledoc """
  Item counts of the forward rules (21 §5.2): the forwarders add theirs every `report_ms` (`add/2`) to
  `forward_rule_counts`, one row per rule, 5-minute bucket and outcome (`sent`, `sampled_out`, `dropped.<reason>`),
  summed over nodes and kept `KET_FORWARD_STATS_DAYS` (7) days; `read/2` answers `forward_rules.stats`. Forwarding is at least once, so a node
  restart or a rule change can count an item twice.
  """
  use Ecto.Schema
  import Ecto.Query

  alias Ket.Otel.Forward.Rule
  alias Ket.Repo

  @bucket_s 300
  # window => {length, point}
  @windows %{
    "1h" => {3_600, 300},
    "24h" => {86_400, 3_600},
    "7d" => {604_800, 21_600},
    "30d" => {2_592_000, 86_400}
  }
  @reasons ~w(lag rejected error)

  @primary_key false
  schema "forward_rule_counts" do
    field :rule_id, Ket.ID.Type, prefix: "fwr", primary_key: true
    field :bucket, :utc_datetime_usec, primary_key: true
    field :outcome, :string, primary_key: true
    field :n, :integer, default: 0
  end

  @doc "The windows `read/2` takes."
  def windows, do: Map.keys(@windows)

  @doc """
  Why a matched item was dropped: `lag` (past `max_lag`), `rejected` (the destination refused the batch), `error`
  (it could not be encoded or sent).
  """
  def reasons, do: @reasons

  @doc "Adds `counts` (`%{{rule_id, outcome} => n}`) to the current bucket and drops rows past the retention."
  @spec add(%{{String.t(), String.t()} => pos_integer()}, DateTime.t()) :: :ok
  def add(counts, now \\ DateTime.utc_now()) do
    ids = counts |> Map.keys() |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
    # a rule deleted meanwhile would fail the whole batch on its foreign key
    live = Repo.all(from(r in Rule, where: r.id in ^ids, select: r.id))
    at = bucket(now, @bucket_s)

    rows =
      for {{id, outcome}, n} <- counts,
          n > 0,
          id in live,
          do: %{rule_id: id, bucket: at, outcome: outcome, n: n}

    if rows != [] do
      Repo.insert_all(__MODULE__, rows,
        on_conflict: from(c in __MODULE__, update: [inc: [n: fragment("EXCLUDED.n")]]),
        conflict_target: [:rule_id, :bucket, :outcome]
      )

      cutoff = DateTime.add(now, -keep_days(), :day)
      Repo.delete_all(from(c in __MODULE__, where: c.rule_id in ^live and c.bucket < ^cutoff))
    end

    :ok
  end

  defp keep_days, do: Application.get_env(:ket, :boot, [])[:forward_stats_days] || 7

  @doc """
  The counts of a rule over `window`: `%{matched, sampled_out, sent, dropped, dropped_by, points}` (`points`: the same
  numbers per 5 minutes, hour, 6 hours or day, oldest first, without empty ones).
  """
  @spec read(String.t(), String.t(), DateTime.t()) :: map()
  def read(rule_id, window, now \\ DateTime.utc_now()) do
    {length, step} = Map.fetch!(@windows, window)
    from = DateTime.add(now, -length, :second)

    rows =
      Repo.all(
        from(c in __MODULE__,
          where: c.rule_id == ^rule_id and c.bucket > ^from,
          select: {c.bucket, c.outcome, c.n}
        )
      )

    points =
      rows
      |> Enum.group_by(fn {at, _, _} -> bucket(at, step) end)
      |> Enum.sort_by(&elem(&1, 0), DateTime)
      |> Enum.map(fn {at, rs} ->
        rs |> totals() |> Map.delete(:dropped_by) |> Map.put(:at, at)
      end)

    rows |> totals() |> Map.put(:points, points)
  end

  defp totals(rows) do
    by = Enum.reduce(rows, %{}, fn {_, o, n}, acc -> Map.update(acc, o, n, &(&1 + n)) end)
    dropped_by = Map.new(@reasons, &{&1, by["dropped." <> &1] || 0})
    dropped = dropped_by |> Map.values() |> Enum.sum()
    sent = by["sent"] || 0
    out = by["sampled_out"] || 0

    %{
      matched: sent + out + dropped,
      sampled_out: out,
      sent: sent,
      dropped: dropped,
      dropped_by: dropped_by
    }
  end

  defp bucket(at, step) do
    s = DateTime.to_unix(at)
    DateTime.from_unix!((s - rem(s, step)) * 1_000_000, :microsecond)
  end
end
