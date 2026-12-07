defmodule Ket.Messaging.Jobs.Resume do
  @moduledoc """
  Re-queues the parked steps of a journey after `journeys.resume` or `journeys.archive` (05 §11.2): pages of 500
  enrollments waiting for `$resume`, each page re-enqueueing the next one. An archived journey's re-queued steps exit
  their enrollments.
  """
  use Oban.Worker, queue: :messaging, max_attempts: 5

  import Ecto.Query, only: [from: 2]

  alias Ket.Messaging.Enrollment
  alias Ket.Messaging.Journeys.Engine

  @page 500

  @impl true
  def perform(%Oban.Job{args: %{"journey_id" => jid} = args}) do
    after_id = args["after"]

    page =
      Ket.Repo.all(
        from(e in Enrollment,
          where: e.journey_id == ^jid and e.waiting_for == "$resume",
          order_by: e.id,
          limit: @page
        )
        |> after_cursor(after_id)
      )

    Enum.each(page, &Engine.unpark/1)

    if length(page) == @page,
      do: {:ok, _} = Oban.insert(new(%{"journey_id" => jid, "after" => List.last(page).id}))

    :ok
  end

  defp after_cursor(q, nil), do: q
  defp after_cursor(q, id), do: from(e in q, where: e.id > ^id)
end
