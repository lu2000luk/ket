defmodule Ket.DataRequests.Limits do
  @moduledoc """
  Rate limits of a data request form (14 §19), counted on the stored submissions, so they hold for hours and days, over
  restarts and on every node: per client address and hour / day, per form and hour, per subject (open requests, and per
  30 days). Two requests at the same moment can pass a limit by one. The `api` source (the app's own backend) has no
  address limit. `burst/1` is a node-local bucket in front of the database.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.Actor
  alias Ket.DataRequests.{Form, Submission}
  alias Ket.{Error, Repo}
  alias Ket.Ingest.RateLimit

  @system %Actor{kind: :system, id: "dsr"}

  @doc "The node-local bucket of an address (`Ket.Ingest.RateLimit`, rate `data_requests`), before any database read."
  @spec burst(String.t()) :: :ok | {:error, Error.t()}
  def burst(ip) do
    with {:error, retry_after} <- RateLimit.check_data_requests(ip),
         do: {:error, limited(retry_after)}
  end

  @doc "The address and form limits: `{:ok, submissions of the address in the last hour}` or `rate_limited`."
  @spec admit(Form.t(), binary() | nil) :: {:ok, non_neg_integer()} | {:error, Error.t()}
  def admit(f, ip_hash) do
    rate = f.protection["rate"]
    now = DateTime.utc_now()
    hour = ip_hash && count(f, ip_hash, now, 3_600)

    cond do
      ip_hash && hour >= rate["ip_per_hour"] -> {:error, limited(3_600)}
      ip_hash && count(f, ip_hash, now, 86_400) >= rate["ip_per_day"] -> {:error, limited(86_400)}
      total(f, now) >= rate["form_per_hour"] -> flood(f, rate["form_per_hour"], now)
      true -> {:ok, hour || 0}
    end
  end

  defp count(f, ip_hash, now, s) do
    since = DateTime.add(now, -s)

    Repo.aggregate(
      from(x in Submission,
        where: x.form_id == ^f.id and x.ip_hash == ^ip_hash and x.inserted_at > ^since
      ),
      :count
    )
  end

  defp total(f, now) do
    since = DateTime.add(now, -3_600)

    Repo.aggregate(
      from(x in Submission, where: x.form_id == ^f.id and x.inserted_at > ^since),
      :count
    )
  end

  defp flood(f, limit, now) do
    window = Calendar.strftime(now, "%Y-%m-%dT%H")

    Ket.Webhooks.enqueue(
      "dsr.form_flood",
      f.env_id,
      @system,
      %{form_id: f.id, slug: f.slug, limit: limit, window: window},
      dedupe: "dsr.form_flood:#{f.id}:#{window}"
    )

    {:error, limited(3_600)}
  end

  defp limited(retry_after),
    do:
      Error.new(:rate_limited, "too many requests; try again later", %{retry_after: retry_after})

  @doc """
  Whether the subject has too many open requests, or too many in 30 days. Only submissions whose requester proved who
  they are count: anybody can type somebody else's address, and must not use up that person's requests.
  """
  @spec subject_full?(Form.t(), binary()) :: boolean()
  def subject_full?(f, hash) do
    rate = f.protection["rate"]
    since = DateTime.add(DateTime.utc_now(), -30, :day)

    q =
      from(x in Submission,
        where: x.env_id == ^f.env_id and x.subject_hash == ^hash and x.inserted_at > ^since,
        where: x.status != "spam" and not is_nil(x.verified_at)
      )

    open =
      from(x in q,
        where:
          x.status in ~w(verified needs_review) or
            (x.status == "accepted" and is_nil(x.closed_at))
      )

    Repo.aggregate(q, :count) >= rate["subject_per_30_days"] or
      Repo.aggregate(open, :count) >= rate["subject_open"]
  end

  @doc "Whether another verification email may go to the submission's address (per submission, per address and day)."
  @spec mail?(Form.t(), Submission.t()) :: boolean()
  def mail?(f, s) do
    rate = f.protection["rate"]
    since = DateTime.add(DateTime.utc_now(), -1, :day)

    sent =
      Repo.one(
        from(x in Submission,
          where: x.env_id == ^s.env_id and x.subject_hash == ^s.subject_hash,
          where: x.inserted_at > ^since,
          select: sum(x.emails_sent)
        )
      ) || 0

    s.emails_sent < rate["emails_per_submission"] and
      to_int(sent) < rate["emails_per_address_day"]
  end

  # Postgres sums integers to a bigint, some drivers to a Decimal
  defp to_int(%Decimal{} = d), do: Decimal.to_integer(d)
  defp to_int(n), do: n
end
