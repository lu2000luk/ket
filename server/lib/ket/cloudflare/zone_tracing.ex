defmodule Ket.Cloudflare.ZoneTracing do
  @moduledoc """
  Trace context between a zone and its origin (28 §19 idea 7, §14, #587): `forward_context` ("Forward to origin") makes
  Cloudflare send its trace on in `traceparent`, so Ket's request traces continue the edge's; `propagation_policy`
  says whether a caller's own trace is taken over at the edge.

  `set/3` writes a zone's settings with the install's token and keeps what was there before in the install's cursor
  (`zone_tracing`); `restore/1` puts it back (`cloudflare.remove`). Without a token the same switch is in the zone's
  dashboard, and `docs/guides/cloudflare.md` shows where.

  https://developers.cloudflare.com/api/resources/zones/subresources/observability/ (beta)
  """
  alias Ket.Cloudflare.{Api, LogpushJobs}
  alias Ket.{Error, Integrations}
  alias Ket.Integrations.Integration

  @fields ~w(enabled forward_context propagation_policy sampling_ratio persist)
  @cursor "zone_tracing"

  @doc "The settings of the install's zone `ref` (id or domain)."
  @spec get(Integration.t(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def get(install, ref) do
    with {:ok, api} <- Api.open(install),
         {:ok, zone} <- LogpushJobs.zone(install, api, ref),
         {:ok, now, _} <- read(api, zone.scope_id),
         do: {:ok, view(zone, now, changed?(install, zone))}
  end

  @doc """
  Changes the settings of zone `ref`: `attrs` as `get/2` shows them (nil leaves one), `dry_run`. Turning
  `forward_context` on also turns tracing on, which it needs, and a zone whose tracing was off then stores nothing at
  Cloudflare (`persist` false) unless `attrs` says so. `{:ok, settings, before, cloudflare request id}`.
  """
  @spec set(Integration.t(), String.t(), map()) ::
          {:ok, map(), map(), String.t() | nil} | {:error, Error.t()}
  def set(install, ref, attrs) do
    with {:ok, api} <- Api.open(install),
         {:ok, zone} <- LogpushJobs.zone(install, api, ref),
         do: Api.locked(api, fn -> set(install, api, zone, attrs) end)
  end

  defp set(install, api, zone, attrs) do
    with {:ok, old, _} <- read(api, zone.scope_id) do
      new = wanted(old, attrs)

      if new == %{} or attrs[:dry_run] == true,
        do: {:ok, view(zone, Map.merge(old, new), changed?(install, zone)), old, nil},
        else: change(api, install, zone, old, new)
    end
  end

  # only what differs
  defp wanted(old, attrs) do
    set =
      for f <- @fields, v <- [attrs[String.to_existing_atom(f)]], v != nil, into: %{}, do: {f, v}

    on =
      if set["forward_context"] == true and old["enabled"] != true,
        do: %{"enabled" => true, "persist" => false},
        else: %{}

    Map.reject(Map.merge(on, set), fn {k, v} -> old[k] == v end)
  end

  defp change(api, install, zone, old, new) do
    keep(install.id, zone, old)

    with {:ok, now, req} <- write(api, zone.scope_id, new),
         do: {:ok, view(zone, now, true), old, req}
  end

  # what was there before the first change; it stays when a call fails, and restoring the same is harmless
  defp keep(install_id, zone, old) do
    Integrations.merge_cursor(install_id, fn cursor ->
      row = %{"name" => zone.scope_name, "before" => old}
      %{@cursor => Map.put_new(cursor[@cursor] || %{}, zone.scope_id, row)}
    end)
  end

  @doc "Puts back every zone `set/3` changed: `[{zone name or id, {:ok, request id} | {:error, error}}]`."
  @spec restore(Integration.t()) :: [{String.t(), {:ok, String.t() | nil} | {:error, Error.t()}}]
  def restore(install) do
    with [_ | _] = zones <- Enum.to_list((install.cursor || %{})[@cursor] || %{}),
         {:ok, api} <- Api.open(install) do
      for {id, row} <- zones do
        {row["name"] || id,
         Api.locked(api, fn -> put_back(api, install.id, id, row["before"]) end)}
      end
    else
      [] -> []
      {:error, e} -> [{"zone tracing", {:error, e}}]
    end
  end

  defp put_back(api, install_id, id, before) do
    case write(api, id, before) do
      {:ok, _, req} -> forget(install_id, id, req)
      {:error, e} -> if Api.gone?(e), do: forget(install_id, id, nil), else: {:error, e}
    end
  end

  defp forget(install_id, id, req) do
    Integrations.merge_cursor(install_id, fn cursor ->
      %{@cursor => Map.delete(cursor[@cursor] || %{}, id)}
    end)

    {:ok, req}
  end

  defp read(api, zone_id) do
    with {:ok, r, meta} <- Api.request(api, "GET", path(zone_id), :zone_tracing_read),
         do: {:ok, Map.take(r || %{}, @fields), meta.request_id}
  end

  defp write(api, zone_id, changes) do
    with {:ok, r, meta} <-
           Api.request(api, "PATCH", path(zone_id), :zone_tracing_write, json: changes),
         do: {:ok, Map.take(r || %{}, @fields), meta.request_id}
  end

  defp path(zone_id), do: ["zones", zone_id, "observability", "tracing", "settings"]

  defp changed?(install, zone),
    do: is_map_key((install.cursor || %{})[@cursor] || %{}, zone.scope_id)

  defp view(zone, s, changed?) do
    %{
      zone_id: zone.scope_id,
      zone: zone.scope_name,
      enabled: s["enabled"] == true,
      forward_context: s["forward_context"] == true,
      propagation_policy: s["propagation_policy"],
      sampling_ratio: s["sampling_ratio"],
      persist: s["persist"] == true,
      changed_by_ket: changed?
    }
  end
end
