defmodule Ket.Growth.DSRStore do
  @moduledoc """
  DSR store `app:referrals` (06 §5.6.2): the person's referral codes (as referrer) and the referral conversions
  they are in (as referrer or referred). Erasure deletes both: a conversion row only dedupes and caps rewards, and
  the rewards themselves were the app's. Offer grants are User Store entries (`app:user_kv`); the growth events
  are `ch:events`.
  """
  @behaviour Ket.Compliance.DSR.Store

  import Ecto.Query, only: [from: 2]

  alias Ket.Compliance.{ExportSink, Subject}
  alias Ket.Growth.{ReferralCode, ReferralConversion}
  alias Ket.Repo

  @impl true
  def name, do: "app:referrals"

  @impl true
  def mode, do: :immediate

  @impl true
  def app_tables, do: ~w(referral_codes referral_conversions)

  @impl true
  def export(%Subject{} = s, sink) do
    codes =
      for c <- Repo.all(codes(s)),
          do: Map.take(c, ~w(code program_id user_id app_user_id inserted_at)a)

    convs =
      for c <- Repo.all(conversions(s)),
          do:
            Map.take(
              c,
              ~w(program_id code referrer_user_id referred_user_id status converted_at)a
            )

    :ok = ExportSink.write(sink, "app:referrals.codes", codes)
    :ok = ExportSink.write(sink, "app:referrals.conversions", convs)
    {:ok, length(codes) + length(convs)}
  end

  @impl true
  def erase(subjects, _opts) do
    {:ok,
     Enum.sum_by(subjects, fn s ->
       {a, _} = Repo.delete_all(conversions(s))
       {b, _} = Repo.delete_all(codes(s))
       a + b
     end)}
  end

  @impl true
  def verify(s, _opts),
    do: {:ok, Repo.aggregate(codes(s), :count) + Repo.aggregate(conversions(s), :count)}

  @impl true
  def restrict(_s, _on), do: :unsupported

  defp codes(s),
    do:
      from(c in ReferralCode,
        where:
          c.env_id == ^s.env_id and (c.user_id in ^s.user_ids or c.app_user_id in ^s.app_user_ids)
      )

  defp conversions(s),
    do:
      from(c in ReferralConversion,
        where:
          c.env_id == ^s.env_id and
            (c.referrer_user_id in ^s.user_ids or c.referred_user_id in ^s.user_ids)
      )
end
