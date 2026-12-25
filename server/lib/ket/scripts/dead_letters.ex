defmodule Ket.Scripts.DeadLetters do
  @moduledoc """
  Dead letters of scripts (03 §10.2): Oban jobs of the `scripts` and `scripts_spill` queues that exhausted their
  attempts (`discarded`),
  kept `KET_JOB_HISTORY_RETENTION_DAYS` (`Ket.Jobs.Prune`). No extra table. A job belongs to the environment in its args (`"env"`), which
  every scripts job carries (`Ket.Scripts.Jobs.WebhookReceive`, `Ket.Scripts.Jobs.Invoke`), so another
  environment's dead letters are `not_found`.

    * `list/2`: newest first, keyset by job id (`before`), at most 100;
    * `retry/2`: back to `available` with its attempts reset, so it runs again with the same args and idempotency
      key;
    * `discard/2`: deletes the job for good and emits `[:ket, :scripts, :dead_letter]` (meta `job_id`, `env_id`,
      `hook`, `action: :discarded`).

  A dead letter shows the hook, attempts, the last errors (Oban's `errors`, at most 3, each message cut at 1 KiB)
  and when it was discarded, never the job args: they can hold webhook bodies and ctx data.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.{Error, Repo}

  @max 100
  @queues ["scripts", "scripts_spill"]

  @spec list(String.t(), keyword()) :: {:ok, %{dead_letters: [map()], next: integer() | nil}}
  def list(env_id, opts \\ []) do
    limit = opts |> Keyword.get(:limit, 50) |> min(@max) |> max(1)

    q =
      from j in Oban.Job,
        where: j.queue in @queues and j.state == "discarded",
        order_by: [desc: j.id],
        limit: ^limit

    q = if b = opts[:before], do: from(j in q, where: j.id < ^b), else: q
    jobs = q |> env(env_id) |> Repo.all()

    {:ok,
     %{
       dead_letters: Enum.map(jobs, &render/1),
       next: if(length(jobs) == limit, do: List.last(jobs).id)
     }}
  end

  @spec retry(String.t(), integer()) :: {:ok, map()} | {:error, Error.t()}
  def retry(env_id, id) do
    with {:ok, job} <- fetch(env_id, id) do
      now = DateTime.utc_now()

      # literal states (the Postgres column is an enum); only this job, only while it is still discarded
      Repo.update_all(
        from(j in Oban.Job,
          where: j.id == ^job.id and j.state == "discarded",
          update: [set: [state: "available", attempt: 0, discarded_at: nil, scheduled_at: ^now]]
        ),
        []
      )
      |> raced(id, %{id: job.id, state: "available"})
    end
  end

  # a concurrent retry or discard won between fetch/2 and the write
  defp raced({1, _}, _id, out), do: {:ok, out}
  defp raced({0, _}, id, _out), do: not_found(id)

  @spec discard(String.t(), integer()) :: {:ok, map()} | {:error, Error.t()}
  def discard(env_id, id) do
    with {:ok, job} <- fetch(env_id, id) do
      with {:ok, _} <-
             Repo.delete_all(
               from(j in Oban.Job, where: j.id == ^job.id and j.state == "discarded")
             )
             |> raced(id, nil) do
        :telemetry.execute([:ket, :scripts, :dead_letter], %{count: 1}, %{
          job_id: job.id,
          env_id: env_id,
          hook: hook(job),
          action: :discarded
        })

        {:ok, %{id: job.id, state: "deleted"}}
      end
    end
  end

  defp fetch(env_id, id) when is_integer(id) do
    q = from j in Oban.Job, where: j.id == ^id and j.queue in @queues and j.state == "discarded"

    case q |> env(env_id) |> Repo.one() do
      nil -> not_found(id)
      job -> {:ok, job}
    end
  end

  defp fetch(_env_id, _id), do: {:error, Error.new(:invalid_input, "id must be a job id")}

  defp not_found(id),
    do: {:error, Error.new(:not_found, "no dead letter #{id} in this environment")}

  # the env in the args, per dialect (jsonb on Postgres, JSON text on the SQLite family)
  defp env(q, env_id) do
    if Repo.dialect() == :postgres,
      do: from(j in q, where: fragment("?->>'env'", j.args) == ^env_id),
      else: from(j in q, where: fragment("json_extract(?, '$.env')", j.args) == ^env_id)
  end

  defp render(job) do
    %{
      id: job.id,
      hook: hook(job),
      worker: job.worker,
      attempts: job.attempt,
      max_attempts: job.max_attempts,
      errors:
        job.errors
        |> Enum.take(-3)
        |> Enum.map(fn e ->
          %{
            at: e["at"],
            attempt: e["attempt"],
            error: String.slice(to_string(e["error"]), 0, 1024)
          }
        end),
      inserted_at: job.inserted_at,
      discarded_at: job.discarded_at
    }
  end

  defp hook(%{args: %{"hook" => h}}) when is_binary(h), do: h

  defp hook(%{args: %{"name" => n}, worker: "Ket.Scripts.Jobs.WebhookReceive"}),
    do: "webhooks.receive:" <> n

  defp hook(_job), do: nil
end
