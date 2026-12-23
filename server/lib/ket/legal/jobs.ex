defmodule Ket.Legal.Jobs do
  @moduledoc false
  # the jobs of the e-signature, queued in the transaction of the change they belong to
  alias Ket.Legal.Jobs.{Mail, Provider}

  # every node runs an Oban instance; only a bare test or boot without one has nobody to run it
  def enqueue(job) do
    if Oban.whereis(Oban), do: {:ok, _} = Oban.insert(job)
    :ok
  end

  def mail(signer_id, kind), do: enqueue(Mail.new(%{signer_id: signer_id, kind: kind}))

  def provider(envelope_id, action, args \\ %{}),
    do: enqueue(Provider.new(Map.merge(%{envelope_id: envelope_id, action: action}, args)))
end
