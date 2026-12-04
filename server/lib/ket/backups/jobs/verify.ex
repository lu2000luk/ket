defmodule Ket.Backups.Jobs.Verify do
  @moduledoc """
  Verifies one catalog row (`Ket.Backups.Lifecycle.verify/3`, 13 §7.4) on the queue `backups`, so a deep read never
  overlaps a backup run. A plan's stored passphrase opens passphrase-only files.
  """
  use Oban.Worker,
    queue: :backups,
    max_attempts: 1,
    unique: [keys: [:backup_id, :level], period: 3_600]

  alias Ket.Backups.{Backup, Lifecycle, Plan, Plans}

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"backup_id" => id, "level" => level}}) do
    case Ket.Repo.get(Backup, id) do
      %Backup{} = row ->
        with {:ok, _} <- Lifecycle.verify(row, level, passphrase: passphrase(row)), do: :ok

      nil ->
        :ok
    end
  end

  defp passphrase(%Backup{plan_id: nil}), do: nil

  defp passphrase(%Backup{plan_id: id}) do
    with %Plan{} = plan <- Ket.Repo.get(Plan, id),
         {:ok, pw} <- Plans.passphrase(plan) do
      pw
    else
      _ -> nil
    end
  end
end
