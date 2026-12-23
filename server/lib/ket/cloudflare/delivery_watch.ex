defmodule Ket.Cloudflare.DeliveryWatch do
  @moduledoc """
  Fires `cloudflare.deliveryChanged` (28 §18.2, #586): each minute the health of every destination and Logpush job
  (`Ket.Cloudflare.Delivery.states/1`) is compared with the state last seen (`watch_state`).

  Getting into a bad state fires its name (`silent`, `failing`, `export_removed`), leaving one fires `recovered`.
  The new state is written only where the old one still stands, so one change fires once however many nodes look. The
  first look at a row is its baseline and fires nothing.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.Cloudflare.{Delivery, Destination, Hooks, LogpushJob}
  alias Ket.Repo

  @doc "One look at every destination and job."
  @spec run(DateTime.t()) :: :ok
  def run(now \\ DateTime.utc_now()) do
    for r <- Delivery.states(now), r.state != r.watch_state, moved?(r), do: changed(r, now)
    :ok
  end

  defp moved?(r) do
    schema = if r.kind == "destination", do: Destination, else: LogpushJob
    q = from(x in schema, where: x.id == ^r.id)

    q =
      if r.watch_state,
        do: from(x in q, where: x.watch_state == ^r.watch_state),
        else: from(x in q, where: is_nil(x.watch_state))

    match?({1, _}, Repo.update_all(q, set: [watch_state: r.state]))
  end

  defp changed(r, now) do
    if change = change(r.watch_state, r.state) do
      at = DateTime.to_unix(now, :millisecond)

      Hooks.fire(r.env_id, "cloudflare.deliveryChanged", "#{r.id}:#{r.state}:#{at}", fn ->
        %{
          "kind" => r.kind,
          "id" => r.id,
          "name" => r.name,
          "signal" => if(r.kind == "destination", do: r.signal),
          "dataset" => if(r.kind == "logpush_job", do: r.signal),
          "change" => change,
          "previous" => r.watch_state,
          "reason" => r.reason,
          "at" => at
        }
      end)
    end
  end

  defp change(nil, _state), do: nil

  defp change(old, new) do
    cond do
      new in Delivery.bad() -> new
      old in Delivery.bad() -> "recovered"
      true -> nil
    end
  end
end
