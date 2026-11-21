defmodule Ket.Scripts.Jobs.Invoke do
  @moduledoc """
  One durable hook invocation as an Oban job (03 §10.1, §10.2): a durable `.background` handler from its call site
  (`Ket.Scripts.Dispatch.DurableBuffer`), an always-durable hook (`Ket.Scripts.Dispatch.enqueue/4`), a durable event
  hook whose first attempt failed (the hook WAL consumer hands it over, queue `scripts`) or that the consumer spilled
  over its budget (queue `scripts_spill`). Args are `Ket.Scripts.Dispatch.durable_jobs/4`'s, plus `a0` (attempts
  already made before the job, so `ctx.invocation.attempt` keeps counting).

    * `perform/1` runs `Ket.Scripts.Dispatch.run_durable/2`: `:ok`; a failure is `{:error, status}` (retried with
      the 03 §10.2 backoff, 5 attempts, then discarded: a dead letter of `Ket.Scripts.DeadLetters`, telemetry
      `[:ket, :scripts, :dead_letter]`); an open breaker snoozes 30 s; `{:cancel, :deployment_gone}` when the script
      no longer handles the hook.
    * A ctx over 48 KiB is stored in `Ket.Storage` (kind `script-ctx`) and the args carry `ctx_ref`; the object is
      deleted when the job succeeds or is cancelled. shortcut: a dead letter's ctx object stays until it is retried
      to success; add a 7-day lifecycle sweep with the S3 backend.
    * `spill/3` inserts invocations, 500 per `Oban.insert_all`. When an insert fails (app DB down) the chunk is
      dropped: `[:ket, :scripts, :hook, :dropped]` (`count`; meta `env`, `reason`), counted by
      `ket_scripts_hook_dropped_total{env}`, and logged as an error. Inserted ones emit
      `[:ket, :scripts, :durable, :enqueued]` (`count`; meta `env`, `queue`).

  `insert_all` does not apply Oban's `unique` (it is the `insert/1` path only), so a re-spilled invocation can be a
  second job: durable hooks are at-least-once and their bridge writes dedupe by the idempotency key (03 §6.3).
  """
  use Oban.Worker,
    queue: :scripts,
    max_attempts: 5,
    unique: [
      keys: [:key],
      period: 86_400,
      states: [:available, :scheduled, :executing, :retryable, :completed]
    ]

  require Logger

  alias Ket.Scripts.Dispatch

  @inline_ctx 48 * 1024
  @chunk 500
  # the durable max (15 min, every always-durable family too) plus the 03 §10.2 slack
  @timeout_ms 900_000 + 5_000
  @breaker_snooze_s 30

  @impl true
  def timeout(_job), do: @timeout_ms

  @impl true
  def backoff(%Oban.Job{attempt: n}),
    do: min(trunc(:math.pow(2, n) * 5), 3_600) + :rand.uniform(5)

  @impl true
  def perform(%Oban.Job{args: a} = job) do
    with {:ok, ctx} <- load_ctx(a) do
      a
      |> Map.put("ctx", ctx)
      |> Dispatch.run_durable((a["a0"] || 0) + job.attempt)
      |> result(job)
    end
  end

  defp result(:ok, %{args: a}), do: cleanup(a)

  defp result({:cancel, _} = cancel, %{args: a}) do
    cleanup(a)
    cancel
  end

  defp result({:error, :circuit_open}, _job), do: {:snooze, @breaker_snooze_s}

  defp result({:error, status}, job) do
    if job.attempt >= job.max_attempts,
      do:
        :telemetry.execute([:ket, :scripts, :dead_letter], %{count: 1}, %{
          job_id: job.id,
          env_id: job.args["env"],
          hook: job.args["hook"]
        })

    {:error, status}
  end

  @doc """
  Inserts durable invocation `args` (`Ket.Scripts.Dispatch.durable_jobs/4`) into `queue` (`:scripts` or
  `:scripts_spill`), 500 per insert; returns how many were stored (see the moduledoc for drops). Opts:
  `schedule_in` (seconds).
  """
  @spec spill([map()], :scripts | :scripts_spill, keyword()) :: non_neg_integer()
  def spill(args, queue, opts \\ []) do
    args
    |> Enum.chunk_every(@chunk)
    |> Enum.reduce(0, fn chunk, n -> n + insert(chunk, queue, opts) end)
  end

  defp insert(chunk, queue, opts) do
    changesets =
      Enum.map(chunk, &new(offload(&1), queue: queue, schedule_in: opts[:schedule_in] || 0))

    stored = changesets |> Oban.insert_all() |> length()
    count(chunk, [:ket, :scripts, :durable, :enqueued], %{queue: queue})
    stored
  rescue
    e -> dropped(chunk, Exception.message(e))
  catch
    kind, reason -> dropped(chunk, inspect({kind, reason}))
  end

  defp dropped(chunk, why) do
    Logger.error(
      "ket scripts: dropped #{length(chunk)} durable hook invocations, the job insert failed: #{why}"
    )

    count(chunk, [:ket, :scripts, :hook, :dropped], %{reason: :insert_failed})
    0
  end

  defp count(chunk, event, meta) do
    for {env, n} <- Enum.frequencies_by(chunk, & &1["env"]),
        do: :telemetry.execute(event, %{count: n}, Map.put(meta, :env, env))
  end

  # 03 §10.2: Oban args stay small; a large ctx goes to object storage
  defp offload(%{"ctx" => ctx} = a) when ctx != nil do
    json = Jason.encode!(ctx)

    if byte_size(json) <= @inline_ctx do
      a
    else
      key =
        Ket.Storage.key(
          %{org_id: a["org"], project_id: a["prj"], env_id: a["env"]},
          "script-ctx",
          a["inv"],
          "json"
        )

      case Ket.Storage.put(key, json) do
        {:ok, _} ->
          %{a | "ctx" => nil, "ctx_ref" => key}

        {:error, reason} ->
          Logger.warning("ket scripts: ctx kept inline, storage failed: #{inspect(reason)}")
          a
      end
    end
  end

  defp offload(a), do: a

  defp load_ctx(%{"ctx_ref" => ref}) when is_binary(ref) do
    with {:ok, json} <- Ket.Storage.get(ref),
         {:ok, ctx} <- Jason.decode(json) do
      {:ok, ctx}
    else
      _ -> {:error, :ctx_unavailable}
    end
  end

  defp load_ctx(a), do: {:ok, a["ctx"] || %{}}

  defp cleanup(%{"ctx_ref" => ref}) when is_binary(ref) do
    _ = Ket.Storage.delete(ref)
    :ok
  end

  defp cleanup(_a), do: :ok
end
