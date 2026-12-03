defmodule Ket.Backups.Jobs.Create do
  @moduledoc """
  Runs a queued backup (`Ket.Backups.create/4`) on the queue `backups` (one at a time, 13 §4). A passphrase comes
  wrapped by the vault (`passphrase_enc`) or, for a plan that stores one (`plan_passphrase` in the spec), from the
  plan, and is unwrapped only here. Not retried: a failed run is recorded on its catalog row and a new backup is a
  new row.
  """
  use Oban.Worker,
    queue: :backups,
    max_attempts: 1,
    unique: [keys: [:backup_id], period: :infinity]

  alias Ket.Backups.{Plan, Plans}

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

  defp passphrase(id, %{"plan_passphrase" => true, "plan_id" => plan_id} = spec, nil) do
    with %Plan{} = plan <- Ket.Repo.get(Plan, plan_id),
         {:ok, pw} when is_binary(pw) <- Plans.passphrase(plan) do
      {:ok, Map.put(spec, "passphrase", pw)}
    else
      _ -> {:error, "the plan passphrase of #{id} could not be unwrapped"}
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
