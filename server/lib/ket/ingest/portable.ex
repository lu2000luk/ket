defmodule Ket.Ingest.Portable do
  @moduledoc """
  A stored event as the 02 §5.2 JSON event another Ket instance ingests again (21 §9.2, §9.4): `from_row/1` of an
  exported `events` row (`Ket.Peering.Rows`), `from_wal/1` of the WAL's `{event, columns}`. The uuid, time, ids,
  consent and property changes stay; the columns enrichment moved out of `properties` go back under their `$` names
  and the country under `$geo_country`.

  shortcut: region, city and the bot mark have no property an instance reads, so they are lost; give them one if
  peers need them.
  """
  alias Ket.Ingest.Enrich

  @nil_uuid "00000000-0000-0000-0000-000000000000"

  @doc "The JSON event of an exported row (string keys, times in epoch ms)."
  @spec from_row(map()) :: map()
  def from_row(r) do
    set = object(r["user_set"])

    event(%{
      name: r["event"],
      ts: r["ts"],
      uuid: r["uuid"],
      anon: r["anonymous_id"],
      app: r["app_user_id"],
      session: r["session_id"],
      consent: r["consent"],
      props: object(r["properties"]),
      column: &r[Atom.to_string(&1)],
      set: set["set"],
      once: set["set_once"],
      unset: set["unset"],
      groups: r["groups"]
    })
  end

  @doc "The JSON event of a WAL entry `{event, columns}`."
  @spec from_wal({tuple(), map()}) :: map()
  def from_wal({ev, cols}) do
    {name, ts, anon, app, session, _ctx, consent, uuid, props, set, once, unset, groups, _} = ev

    event(%{
      name: name,
      ts: ts,
      uuid: text(uuid),
      anon: anon,
      app: app,
      session: text(session),
      consent: consent,
      props: object(props),
      column: &cols[&1],
      set: object(set),
      once: object(once),
      unset: unset,
      groups: Map.new(groups || [])
    })
  end

  defp event(e) do
    promoted =
      for {key, col} <- Enrich.promoted(), v = present(e.column.(col)), into: %{}, do: {key, v}

    country = present(e.column.(:country_code))
    promoted = if country, do: Map.put(promoted, "$geo_country", country), else: promoted

    %{
      "event" => e.name,
      "ts" => e.ts,
      "uuid" => e.uuid,
      "anonymous_id" => present(e.anon),
      "app_user_id" => present(e.app),
      "session_id" => present(e.session),
      "consent" => e.consent,
      "properties" => Map.merge(promoted, e.props),
      "set" => filled(e.set),
      "set_once" => filled(e.once),
      "unset" => filled(e.unset),
      "groups" => filled(e.groups)
    }
    |> Map.reject(fn {_, v} -> v == nil end)
  end

  defp present(v), do: if(v in [nil, "", @nil_uuid], do: nil, else: v)
  defp filled(v), do: if(v in [nil, "", [], %{}], do: nil, else: v)

  defp text(<<_::128>> = bin), do: Ecto.UUID.load!(bin)
  defp text(_), do: nil

  defp object(%{} = m), do: m

  defp object(s) when is_binary(s) do
    case Jason.decode(s) do
      {:ok, %{} = m} -> m
      _ -> %{}
    end
  end

  defp object(_), do: %{}
end
