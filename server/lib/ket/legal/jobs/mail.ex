defmodule Ket.Legal.Jobs.Mail do
  @moduledoc """
  Sends one message to a signer or to the member who sent the envelope (`Ket.Legal.SignMail`). The arguments name the row
  and the message, never an address or a secret: both are read and made when it runs.
  """
  use Oban.Worker, queue: :default, max_attempts: 8

  alias Ket.Legal.SignMail

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: n}), do: min(15 * Integer.pow(2, n), 1_800)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"signer_id" => id, "kind" => kind}}),
    do: SignMail.signer(id, kind)

  def perform(%Oban.Job{args: %{"envelope_id" => id, "member_id" => member, "kind" => kind}}),
    do: SignMail.sender(id, member, kind)
end
