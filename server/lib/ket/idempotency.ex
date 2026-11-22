defmodule Ket.Idempotency do
  @moduledoc """
  `Idempotency-Key` for app API writes (01 §9.4): the first request with a key runs and its response is stored for
  24 h; a retry with the same key and the same request (method, path, query and body hash) gets that response
  again without running anything; the same key with a different request is a `conflict`, and so is a retry while
  the first request still runs (`retry_after` 1 s). Keys are per caller (`scope`), so two credentials never see
  each other's responses.

  - `begin/4` claims a key at `now`: `:new` (run it, then `finish/5` or `release/3` with the same `now`),
    `{:replay, status, body}` or `{:error, %Ket.Error{}}`.
  - A 5xx response is not kept (`finish/5` releases the key) so the client can retry; nor is a request that died
    mid-flight: its claim is taken over after 10 min. Finishing matches the claim's `inserted_at`, so a stale
    finisher never overwrites a newer claim.
  - A response stored with a `nil` body (an Op whose output holds a secret) is never replayed: a retry is a
    `conflict`.
  - `Ket.Idempotency.Jobs.Prune` (hourly) deletes keys older than 24 h.
  """
  use Boundary, deps: [Ket.Error, Ket.Repo], exports: []

  import Ecto.Query, only: [from: 2]

  alias Ket.{Error, Repo}
  alias Ket.Idempotency.Jobs.Prune
  alias Ket.Idempotency.Key

  @ttl_s 86_400
  @stale_s 600

  @doc false
  def ttl_s, do: @ttl_s

  @doc "The Oban queues and crontab of this context (`Ket.Application.jobs/0`)."
  def jobs, do: [crontab: [Prune.cron()]]

  @spec begin(String.t(), String.t(), binary(), DateTime.t()) ::
          :new | {:replay, pos_integer(), binary()} | {:error, Error.t()}
  def begin(scope, key, hash, now \\ DateTime.utc_now()) do
    row = %{scope: scope, key: key, request_hash: hash, inserted_at: now}

    case Repo.insert_all(Key, [row], on_conflict: :nothing, conflict_target: [:scope, :key]) do
      {1, _} -> :new
      {0, _} -> existing(scope, key, hash, now)
    end
  end

  defp existing(scope, key, hash, now) do
    case Repo.get_by(Key, scope: scope, key: key) do
      # released or pruned in between: claim it again
      nil ->
        begin(scope, key, hash, now)

      %Key{} = k ->
        case verdict(k, hash, DateTime.diff(now, k.inserted_at)) do
          :expired ->
            # only that exact row: a concurrent taker's fresh claim stays
            Repo.delete_all(
              from(r in Key,
                where: r.scope == ^scope and r.key == ^key and r.inserted_at == ^k.inserted_at
              )
            )

            begin(scope, key, hash, now)

          other ->
            other
        end
    end
  end

  defp verdict(_key, _hash, age) when age >= @ttl_s, do: :expired
  defp verdict(%Key{status: nil}, _hash, age) when age >= @stale_s, do: :expired

  defp verdict(%Key{request_hash: h}, hash, _age) when h != hash,
    do:
      {:error,
       Error.new(:conflict, "this Idempotency-Key was already used for a different request")}

  defp verdict(%Key{status: nil}, _hash, _age),
    do:
      {:error,
       Error.new(:conflict, "a request with this Idempotency-Key is still running", %{
         retry_after: 1
       })}

  defp verdict(%Key{body: nil}, _hash, _age),
    do:
      {:error,
       Error.new(
         :conflict,
         "this Idempotency-Key was used for a request whose response held a secret; it is not kept or replayed"
       )}

  defp verdict(%Key{status: status, body: body}, _hash, _age), do: {:replay, status, body}

  @doc """
  Stores the response of the key claimed at `claimed_at`; a 5xx releases the key instead, so a retry runs again.
  A `nil` body keeps only the fact that it ran (a retry is a `conflict`).
  """
  @spec finish(String.t(), String.t(), DateTime.t(), pos_integer(), binary() | nil) :: :ok
  def finish(scope, key, claimed_at, status, _body) when status >= 500,
    do: release(scope, key, claimed_at)

  def finish(scope, key, claimed_at, status, body) do
    Repo.update_all(claim(scope, key, claimed_at), set: [status: status, body: body])
    :ok
  end

  @doc "Releases the key claimed at `claimed_at` (a transient failure, a crash): a retry runs again."
  @spec release(String.t(), String.t(), DateTime.t()) :: :ok
  def release(scope, key, claimed_at) do
    Repo.delete_all(claim(scope, key, claimed_at))
    :ok
  end

  defp claim(scope, key, claimed_at),
    do:
      from(r in Key,
        where: r.scope == ^scope and r.key == ^key and r.inserted_at == ^claimed_at
      )

  @doc false
  # keys older than the 24 h window at `now`; the number deleted
  def prune(now \\ DateTime.utc_now()) do
    cutoff = DateTime.add(now, -@ttl_s)
    {n, _} = Repo.delete_all(from(r in Key, where: r.inserted_at < ^cutoff))
    n
  end
end
