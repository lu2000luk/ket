defmodule Ket.Backups.Jobs.Create do
  @moduledoc """
  Runs a queued backup (`Ket.Backups.create/3`) on the queue `backups` (one at a time, 13 §4). A passphrase comes
  wrapped by the vault (`passphrase_enc`) and is unwrapped only here. Not retried: a failed run is recorded on its
  catalog row and a new backup is a new row.
  """
  use Oban.Worker,
    queue: :backups,
    max_attempts: 1,
    unique: [keys: [:backup_id], period: :infinity]

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"backup_id" => id, "spec" => spec} = args}) do
    case passphrase(id, spec, args["passphrase_enc"]) do
      {:ok, spec} ->
        with {:ok, _row} <- Ket.Backups.run(id, spec), do: :ok

      {:error, message} ->
        Ket.Backups.fail(id, message)
        {:error, message}
    end
  end

  defp passphrase(_id, spec, nil), do: {:ok, spec}

  defp passphrase(id, spec, enc) do
    with {:ok, env} <- Base.decode64(enc),
         {:ok, pw} <- Ket.Vault.decrypt(env, "ket-backup-job:" <> id) do
      {:ok, Map.put(spec, "passphrase", pw)}
    else
      _ -> {:error, "the passphrase of #{id} could not be unwrapped"}
    end
  end
end
