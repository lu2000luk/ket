defmodule Ket.Compliance.Jobs.UserDeleted do
  @moduledoc """
  The `users.deleted` hook (03 §6, always durable, retry): once an erase request is logically complete, every
  handler runs once per erased `usr_` id with ctx `{user: null, deleted: {id, appId, dsrId}, invocation:
  {attempt}}` (`UserDeletedContext`), trigger `dsr:<dsr_id>:<usr_id>`, through the hook runner
  (`config :ket, Ket.Compliance.DSR, hooks:`, default `Ket.Scripts.Dispatch.run_job/4`, called as a module:
  scripts depend on compliance, not the reverse). A failed handler fails the job: backoff, 5 attempts.
  """
  use Oban.Worker,
    queue: :compliance,
    max_attempts: 5,
    unique: [period: :infinity, keys: [:dsr_id], states: [:available, :scheduled, :retryable]]

  alias Ket.Compliance.DSR

  @hook "users.deleted"

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(16)

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: n}), do: min(trunc(:math.pow(2, n) * 5), 3_600)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"dsr_id" => id}} = job) do
    case DSR.deleted_users(id) do
      {:ok, r, users} ->
        Enum.reduce_while(users, :ok, fn user, :ok -> run(r.env_id, id, user, job.attempt) end)

      :none ->
        :ok
    end
  end

  defp run(env_id, id, {usr, app}, attempt) do
    ctx = fn ->
      %{user: nil, deleted: %{id: usr, appId: app, dsrId: id}, invocation: %{attempt: attempt}}
    end

    case hooks().run_job(env_id, @hook, ctx, trigger_id: "dsr:#{id}:#{usr}") do
      {:error, _} = e -> {:halt, e}
      _none_or_ok -> {:cont, :ok}
    end
  end

  defp hooks,
    do: Application.get_env(:ket, Ket.Compliance.DSR, [])[:hooks] || Ket.Scripts.Dispatch
end
