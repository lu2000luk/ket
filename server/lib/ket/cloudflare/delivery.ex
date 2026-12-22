defmodule Ket.Cloudflare.Delivery do
  @moduledoc """
  Delivery health of Cloudflare destinations (28 §9), from Ket's side (the last delivery) and Cloudflare's (the job
  status and problems `refresh/1` reads with an API-mode install's health check). The state of one is the first that
  holds:

    * `failing`: Cloudflare says its last delivery failed, or the destination is gone, turned off or points elsewhere;
    * `export_removed`: a deploy took it out of a worker Ket had turned on;
    * `silent`: it delivered before, but nothing for `silence_after_s` (0 = never silent);
    * `waiting`: nothing arrived yet; after `KET_CLOUDFLARE_FIRST_DELIVERY_H` with a checklist;
    * `ok`.

  `rows/1` is what the alert metric `cloudflare.delivery` counts; every row has a `kind`, so that other deliveries
  (Logpush jobs, #582) can join it.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.Cloudflare
  alias Ket.Cloudflare.{Api, Destination, Destinations, Remote, WorkerExports}
  alias Ket.Repo

  # Cloudflare's side is read every 5 minutes; older than this it says nothing about now
  @fresh_s 3_600

  @bad ~w(failing export_removed silent)

  @doc "The states that need somebody."
  def bad, do: @bad

  @doc "Seconds without a delivery after which `d` is silent; 0 = never."
  @spec silence_after(Destination.t()) :: non_neg_integer()
  def silence_after(d), do: d.silence_after_s || Cloudflare.setting(:cloudflare_silence_after_s)

  @doc "Cloudflare's side as last read; nil when it never was."
  @spec cloudflare(Destination.t()) :: map() | nil
  def cloudflare(%Destination{cloudflare_checked_at: nil}), do: nil

  def cloudflare(d),
    do: %{
      last_complete: d.cloudflare_last_complete,
      last_error: d.cloudflare_last_error,
      error: d.cloudflare_error,
      problem: d.cloudflare_problem,
      workers: d.cloudflare_workers || [],
      checked_at: d.cloudflare_checked_at
    }

  @doc "The health of each destination by id: `%{state, reason, checklist}`."
  @spec of([Destination.t()], DateTime.t()) :: %{String.t() => map()}
  def of(destinations, now \\ DateTime.utc_now()) do
    removed =
      destinations
      |> Enum.map(& &1.integration_id)
      |> Enum.filter(& &1)
      |> Enum.uniq()
      |> WorkerExports.removed()

    Map.new(destinations, fn d ->
      {state, reason} = state(d, removed[{d.integration_id, d.account_id, d.name}] || [], now)
      list = if state == "waiting", do: checklist(d, now), else: []
      {d.id, %{state: state, reason: reason, checklist: list}}
    end)
  end

  @doc "Every destination of `env_ids` with its state, for alert rules."
  @spec rows([String.t()], DateTime.t()) :: [map()]
  def rows(env_ids, now \\ DateTime.utc_now()) do
    destinations = Repo.all(from(d in Destination, where: d.env_id in ^env_ids))
    health = of(destinations, now)

    for d <- destinations do
      %{
        env_id: d.env_id,
        kind: "destination",
        name: d.name,
        signal: to_string(d.signal),
        state: health[d.id].state
      }
    end
  end

  @doc "Reads Cloudflare's side of an install (its health check): what needs somebody, in words."
  @spec refresh(map()) :: [String.t()]
  def refresh(install) do
    api = Api.resolved(install)
    Remote.refresh(api) ++ WorkerExports.recheck(api)
  end

  defp state(d, removed, now) do
    cond do
      why = failing(d, now) ->
        {"failing", why}

      removed != [] ->
        {"export_removed",
         "A deploy removed the export of #{Enum.join(removed, ", ")}. Add it to the Worker's Wrangler config, or " <>
           "turn it on again with cloudflare_workers.enable."}

      d.items + d.sampled + d.rejected == 0 or d.last_delivery_at == nil ->
        {"waiting", "No data has arrived yet."}

      silent?(d, now) ->
        {"silent", silence(d)}

      true ->
        {"ok", nil}
    end
  end

  # what Cloudflare said lately, or nil
  defp failing(%{cloudflare_checked_at: nil}, _now), do: nil

  defp failing(d, now) do
    cond do
      DateTime.diff(now, d.cloudflare_checked_at) >= @fresh_s ->
        nil

      d.cloudflare_problem ->
        d.cloudflare_problem

      failed?(d) ->
        "Cloudflare's last delivery failed: #{d.cloudflare_error || "it gives no reason"}."

      true ->
        nil
    end
  end

  defp failed?(%{cloudflare_last_error: nil}), do: false
  defp failed?(%{cloudflare_last_complete: nil}), do: true

  defp failed?(d),
    do: DateTime.compare(d.cloudflare_last_error, d.cloudflare_last_complete) == :gt

  # the last delivery is written every flush, so a shorter silence cannot be seen
  defp silent?(d, now) do
    after_s = silence_after(d)

    after_s > 0 and
      DateTime.diff(now, d.last_delivery_at) >
        max(after_s, Cloudflare.setting(:cloudflare_flush_s) + 60)
  end

  defp silence(d) do
    why =
      if d.last_error_at && DateTime.compare(d.last_error_at, d.last_delivery_at) == :gt,
        do: " Ket refused the last one: #{d.last_error}",
        else: " If its Workers simply get no requests, raise silence_after_s, or set it to 0."

    "Nothing arrived since #{DateTime.truncate(d.last_delivery_at, :second)}." <> why
  end

  defp checklist(d, now) do
    if DateTime.diff(now, d.inserted_at) <
         Cloudflare.setting(:cloudflare_first_delivery_h) * 3_600 do
      []
    else
      [
        Destinations.public_note(),
        d.verified_at == nil &&
          "Cloudflare has not reached Ket yet: check that the destination at Cloudflare is named #{d.name}, sends to " <>
            "#{Destinations.endpoint(d.signal)} and is turned on.",
        not Destinations.live?(Destinations.keys([d])[d.key_id]) &&
          "Its key is revoked or expired: issue a new one with cloudflare_destinations.rotate_key.",
        Destinations.otel_off?(d.env_id) &&
          "The OTLP receiver is off for this environment: turn it on with otel_settings.update.",
        "The Worker's config must name #{d.name} under observability.#{d.signal}.destinations, and the Worker must " <>
          "have been deployed after that.",
        "The Worker must have had requests, with a head_sampling_rate above 0 (at 0.01 only one in a hundred is sent)."
      ]
      |> Enum.filter(&is_binary/1)
    end
  end
end
