defmodule Ket.Revenue.Jobs.Backfill do
  @moduledoc """
  The Stripe backfill (Op `revenue_sources.backfill`, queue `revenue`): one job per API page
  (`Ket.Revenue.Stripe.backfill_page/3`), each inserting the next page's job after its rows are in the WAL, so a
  crash resumes at the page it was on. One backfill per source at a time: `Ket.Revenue.start_backfill/2` refuses
  while `backfill_status` is `running` and a backfill job of the source is still pending or executing. The source's `backfill_status` goes `running` → `done`, or `failed` with `backfill_error` (an HTTP status
  or transport reason, never a response body) after the last attempt.
  """
  use Oban.Worker, queue: :revenue, max_attempts: 5

  alias Ket.Repo
  alias Ket.Revenue
  alias Ket.Revenue.{Record, Source, Stripe}

  @impl true
  def perform(%Oban.Job{args: %{"source" => id} = a} = job) do
    with %{provider: :stripe, api_key: key} = src when is_binary(key) <- Revenue.live_source(id),
         {:ok, n, next} <-
           Stripe.backfill_page(src, a["phase"] || Stripe.first_phase(), a["cursor"]),
         :ok <- Record.write(src, n, Revenue.settings(src.env_id)) do
      case next do
        :done ->
          Revenue.backfill_finished(src, nil)
          :ok

        {phase, cursor} ->
          {:ok, _} = %{source: id, phase: phase, cursor: cursor} |> new() |> Oban.insert()

          :ok
      end
    else
      {:error, reason} = error ->
        if job.attempt >= job.max_attempts,
          do: Revenue.backfill_finished(Revenue.live_source(id), reason)

        error

      # disabled, deleted or without its api_key now: the backfill ends instead of staying `running`
      _unavailable ->
        Revenue.backfill_finished(Repo.get(Source, id), :source_unavailable)
        :ok
    end
  end
end
