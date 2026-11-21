defmodule Ket.PeerBoot do
  @moduledoc false
  # test-only code: unchecked boundary
  use Boundary, check: [in: false, out: false]

  @doc "Runs on a peer node: PubSub and the key cache, unlinked so they outlive the `:peer.call` process."
  def start do
    {:ok, sup} =
      Supervisor.start_link([{Phoenix.PubSub, name: Ket.PubSub}, {Ket.Keys.Cache, load: false}],
        strategy: :one_for_one
      )

    Process.unlink(sup)
    :ok
  end
end
