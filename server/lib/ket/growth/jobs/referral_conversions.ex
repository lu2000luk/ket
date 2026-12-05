defmodule Ket.Growth.Jobs.ReferralConversions do
  @moduledoc """
  Every 10 min: `Ket.Growth.Referrals.check_conversions/2` for every active referral program (05 §14.1). A
  program whose analytics read fails keeps its cursor and is retried on the next run.
  """
  use Oban.Worker, queue: :default, max_attempts: 1, unique: [period: 540]

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ket.Growth.{ReferralProgram, Referrals}
  alias Ket.Repo

  @impl Oban.Worker
  def perform(_job) do
    for p <- Repo.all(from(p in ReferralProgram, where: p.status == "active")) do
      case Referrals.check_conversions(p) do
        {:ok, _} ->
          :ok

        {:error, e} ->
          Logger.warning("referral program #{p.id}: conversion check failed: #{inspect(e)}")
      end
    end

    :ok
  end
end
