defmodule Ket.Crashes.Jobs.Digest do
  @moduledoc """
  Email digests of new crash issues (06 §2.10 digest mode): hourly (minute 5, queue `webhooks`), every enabled rule
  with a `digest` window (`hour | day | week`) whose window since `digest_sent_at` has passed gets one mail per email
  action listing the issues created in the env in that window (highest priority first, at most 50 listed). An
  empty window sends nothing. The window moves on only when every email action was sent, so a failed SMTP send is
  retried by the next run.
  """
  use Oban.Worker, queue: :webhooks, max_attempts: 3, unique: [period: 3000]

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ket.Alerts.Channels
  alias Ket.Crashes.{AlertRule, Issue, Report}
  alias Ket.Repo

  @windows %{"hour" => 3600, "day" => 86_400, "week" => 604_800}
  @adverbs %{"hour" => "hourly", "day" => "daily", "week" => "weekly"}
  # the cron's start jitter: a window counts as passed this many seconds early
  @slack_s 120
  @max_listed 50

  @doc "The crontab entry."
  def cron, do: {"5 * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    now = DateTime.utc_now()

    for rule <- Repo.all(from(r in AlertRule, where: r.enabled and not is_nil(r.digest))),
        due?(rule, now) do
      digest(rule, now)
    end

    :ok
  end

  defp due?(rule, now) do
    since = rule.digest_sent_at || rule.inserted_at
    DateTime.diff(now, since, :second) >= Map.fetch!(@windows, rule.digest) - @slack_s
  end

  @doc "Sends the digest of `rule` for the window ending at `now` and moves the window (see the moduledoc)."
  @spec digest(AlertRule.t(), DateTime.t()) :: :ok | {:error, String.t()}
  def digest(rule, now) do
    since = rule.digest_sent_at || rule.inserted_at

    q =
      from(i in Issue,
        where:
          i.env_id == ^rule.env_id and i.inserted_at >= ^since and i.inserted_at < ^now and
            is_nil(i.merged_into_id)
      )

    case send_digest(rule, q, Repo.aggregate(q, :count)) do
      :ok ->
        rule |> Ecto.Changeset.change(digest_sent_at: now) |> Repo.update!()
        :ok

      {:error, m} ->
        Logger.warning("crash digest of rule #{rule.id} not sent: #{m}")
        {:error, m}
    end
  end

  defp send_digest(_rule, _q, 0), do: :ok

  defp send_digest(rule, q, total) do
    case for(%{"type" => "email"} = a <- rule.actions, do: a) do
      [] ->
        :ok

      emails ->
        order = [desc: :priority, asc: :inserted_at]
        issues = Repo.all(from(i in q, order_by: ^order, limit: @max_listed))
        msg = message(rule, issues, total)
        emails |> Enum.map(&Channels.deliver(&1, msg)) |> Enum.find(:ok, &(&1 != :ok))
    end
  end

  defp message(rule, issues, total) do
    slug =
      case Ket.Tenancy.get_environment(rule.env_id) do
        %{project_id: p} -> (Ket.Tenancy.get_project(p) || %{slug: "issue"}).slug
        _ -> "issue"
      end

    lines =
      for i <- issues,
          do:
            "#{Report.short_id(slug, i)} #{i.title} (priority #{i.priority_override || i.priority}, #{i.times_seen} events)"

    more = if total > length(issues), do: ["… and #{total - length(issues)} more"], else: []

    %{
      title:
        "#{total} new crash issue#{if total == 1, do: "", else: "s"} (#{@adverbs[rule.digest]} digest: #{rule.name})",
      text: Enum.join(lines ++ more, "\n"),
      url: nil,
      severity: "info",
      dedup_key: rule.id,
      file: nil,
      data: %{},
      action: :trigger
    }
  end
end
