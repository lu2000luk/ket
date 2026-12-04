defmodule Ket.Backups.Jobs.Restore do
  @moduledoc """
  Runs a queued restore (`Ket.Backups.Restore.start/4`, Op `restores.create`) on the queue `backups`, one at a
  time with backups (13 §8). The passphrase comes wrapped by the vault (`passphrase_enc`) and is unwrapped only
  here. Not retried: a failed or killed restore is resumed by a new `restores.create` with `resume` and its id.
  """
  use Oban.Worker,
    queue: :backups,
    max_attempts: 1,
    unique: [
      keys: [:restore_id],
      period: :infinity,
      states: [:available, :scheduled, :executing, :retryable]
    ]

  alias Ket.Backups.Restore

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"restore_id" => id, "params" => params} = args}) do
    case passphrase(id, args["passphrase_enc"]) do
      {:ok, pw} ->
        case Restore.run(id, Map.put(params, "passphrase", pw)) do
          {:ok, _report} -> :ok
          {:error, e} -> {:error, e.message}
        end

      {:error, message} ->
        Restore.fail(id, message)
        {:error, message}
    end
  end

  defp passphrase(_id, nil), do: {:ok, nil}

  defp passphrase(id, enc) do
    with {:ok, env} <- Base.decode64(enc),
         {:ok, pw} <- Ket.Vault.decrypt(env, Restore.passphrase_context(id)) do
      {:ok, pw}
    else
      _ -> {:error, "the passphrase of #{id} could not be unwrapped"}
    end
  end
end
