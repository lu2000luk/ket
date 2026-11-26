defmodule Ket.Crashes.Jobs.IgnoreConditions do
  @moduledoc """
  Every minute (06 §2.7.1): unignores the ignored issues whose `until_*` condition is met (`until_date` passed;
  `until_count` / `until_users` occurrences or users since the ignore, or within `window_s` when set, counted
  exactly in ClickHouse `crash_occurrences`), with a `status` activity (`reason: ignore_condition`) and
  `{:issue_unignored, env_id, issue_id}` on `"iss:<env_id>"`; and ages substatuses: `new` 7 days after first
  seen and `regressed` 7 days after the regression become `ongoing`. An unavailable ClickHouse skips the
  count conditions until the next run.
  """
  use Oban.Worker, queue: :default, max_attempts: 3, unique: [period: 60]

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ket.Crashes.{Issue, IssueActivity}
  alias Ket.Repo

  @age_s 7 * 86_400
  @zero "00000000-0000-0000-0000-000000000000"

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"* * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    run(DateTime.utc_now(), database: database())
    :ok
  end

  # the ClickHouse database of `KET_CH_URL`'s path, as the Ops read it
  defp database do
    case Application.get_env(:ket, :boot, [])[:ch_url] do
      url when is_binary(url) ->
        case URI.parse(url).path do
          p when p in [nil, "", "/"] -> "ket"
          p -> String.trim_leading(p, "/")
        end

      _ ->
        "ket"
    end
  end

  @doc "One sweep at `now`; `opts`: ClickHouse `:conn` / `:database`. Returns the unignored issue ids."
  @spec run(DateTime.t(), keyword()) :: [String.t()]
  def run(now, opts \\ []) do
    age(now)

    ignored =
      Repo.all(from(i in Issue, where: i.status == "ignored" and not is_nil(i.ignore_condition)))

    for i <- ignored, met?(i, now, opts), do: unignore(i, now)
  end

  defp age(now) do
    cutoff = DateTime.add(now, -@age_s, :second)

    Repo.update_all(
      from(i in Issue, where: i.substatus == "new" and i.first_seen_at < ^cutoff),
      set: [substatus: "ongoing", updated_at: now]
    )

    Repo.update_all(
      from(i in Issue,
        where:
          i.substatus == "regressed" and not is_nil(i.regressed_at) and i.regressed_at < ^cutoff
      ),
      set: [substatus: "ongoing", updated_at: now]
    )
  end

  defp met?(%{ignore_condition: %{"mode" => "until_date", "until" => until}}, now, _opts) do
    case DateTime.from_iso8601(until) do
      {:ok, at, _} -> DateTime.compare(now, at) != :lt
      _ -> false
    end
  end

  defp met?(%{ignore_condition: %{"mode" => mode, "count" => n} = c} = i, now, opts)
       when mode in ["until_count", "until_users"] and is_integer(n) do
    since =
      case {c["window_s"], DateTime.from_iso8601(c["since"] || "")} do
        {w, _} when is_integer(w) -> DateTime.add(now, -w, :second)
        {_, {:ok, at, _}} -> at
        _ -> now
      end

    case count(i, mode, since, opts) do
      {:ok, seen} -> seen >= n
      {:error, _} -> false
    end
  end

  defp met?(_issue, _now, _opts), do: false

  defp count(issue, mode, since, opts) do
    {:ok, bin} = Ket.ID.decode(issue.id, "iss")
    {:ok, env} = Ket.ID.decode(issue.env_id, "env")
    db = Keyword.get(opts, :database, "ket")
    true = db =~ ~r/\A[A-Za-z_][A-Za-z0-9_]{0,62}\z/

    agg =
      if mode == "until_users",
        do: "uniqExactIf(user_id, user_id != toUUID('#{@zero}'))",
        else: "uniqExact(uuid)"

    sql = """
    SELECT #{agg} FROM #{db}.crash_occurrences
    WHERE env_id = {env:UUID} AND issue_id = {issue:UUID} AND ts >= fromUnixTimestamp64Milli({since:Int64}, 'UTC')
    """

    params = %{
      "env" => Ecto.UUID.load!(env),
      "issue" => Ecto.UUID.load!(bin),
      "since" => DateTime.to_unix(since, :millisecond)
    }

    case Ket.Analytics.query({sql, params}, conn: Keyword.get(opts, :conn, :read)) do
      {:ok, %{rows: [[n]]}} -> {:ok, n}
      {:error, e} -> {:error, e}
    end
  catch
    :exit, e ->
      Logger.warning("crash ignore conditions: ClickHouse unavailable: #{inspect(e)}")
      {:error, e}
  end

  defp unignore(i, now) do
    Repo.transact(fn ->
      Repo.update_all(from(x in Issue, where: x.id == ^i.id and x.status == "ignored"),
        set: [
          status: "unresolved",
          substatus: "ongoing",
          ignore_condition: nil,
          ignored_at: nil,
          updated_at: now
        ]
      )

      Repo.insert_all(IssueActivity, [
        IssueActivity.row(
          i.id,
          "status",
          {"system", nil},
          %{
            "from" => "ignored",
            "to" => "unresolved",
            "reason" => "ignore_condition",
            "ignore" => i.ignore_condition
          },
          now
        )
      ])

      Repo.after_commit(fn ->
        Phoenix.PubSub.broadcast(
          Ket.PubSub,
          "iss:" <> i.env_id,
          {:issue_unignored, i.env_id, i.id}
        )
      end)

      {:ok, i.id}
    end)
    |> elem(1)
  end
end
