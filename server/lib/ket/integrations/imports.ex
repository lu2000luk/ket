defmodule Ket.Integrations.Imports do
  @moduledoc """
  The analytics import framework (12 §9, R-30 (6), #243): what every event-source kind (`posthog`, later `umami` and
  `matomo`) shares between its adapter and the ingest pipeline. An adapter turns the source's records into Ket JSON
  events (02 §5.2) keyed by the source's own event id and hands them to `write/4`:

    * **Ids** (12 §9.3): the event `uuid` is a UUIDv8 of (install id, source id) (`uuid/2`), so a redelivery, an
      overlapping poll or a repeated backfill collapses on the uuid dedupe of every backend (02 §6.7).
    * **Marking**: `events.source` = `import:<kind>`; properties `$import_integration` (`int_` id) and
      `$import_id` (the source id).
    * **Rules** (install config): `include` (only these names; identity events `$identify`, `$create_alias` and
      `$set` always pass), `exclude`, `rename` (source name => Ket name).
    * **Consent** (`consent_basis`): `source_collected` (default: the customer attests its collector had consent)
      or `anonymize` (identity, sessions and person properties dropped; each event its own anonymous id, so
      aggregates stay right and no user is built). The env's PII policy runs at ingest as for SDK events.
    * **Overlap** (12 §9.4, `overlap`): `separate` (default, both kept; the env's primary analytics source decides
      what insights count) or `prefer_sdk`: a live import drops an event when a Ket SDK event of the same user and
      name within 2 s exists (`Ket.Integrations.Imports.Dedupe`, one bounded read per batch).
    * **Modes**: `:live` (push and polling) fires event hooks like SDK events; `:backfill` has `/i/v1/import`
      semantics (no skew correction, no hooks, any timestamp within retention).

  Events land in the env of the install (`env_id`), or the `env_id` setting for org and project installs.
  `primary_source/1` is the env setting insights read (12 §9.4).
  """
  alias Ket.Integrations
  alias Ket.Integrations.Imports.Dedupe

  # not `ket`: what a peer collected counts like the env's own events (nobody collected it twice)
  @event_kinds ~w(posthog)
  @batch 1000
  @identity ~w($identify $create_alias $set)

  @doc "The kinds that import raw events (`events.source = import:<kind>`)."
  @spec event_kinds() :: [String.t()]
  def event_kinds, do: @event_kinds

  @doc "The settings every event-source kind shares (merged into its `config_schema/0` properties)."
  @spec config_properties() :: map()
  def config_properties,
    do: %{
      "env_id" => %{
        "type" => "string",
        "pattern" => "^env_[0-9a-z]{26}$",
        "title" => "Environment",
        "description" => "Where imported events land, for org and project installs"
      },
      "overlap" => %{
        "type" => "string",
        "title" => "When Ket's SDK runs too",
        "enum" => ["separate", "prefer_sdk"],
        "default" => "separate",
        "description" =>
          "separate keeps both (insights count the primary source); prefer_sdk drops an imported event a Ket " <>
            "SDK event of the same user and name within 2 s matches"
      },
      "consent_basis" => %{
        "type" => "string",
        "title" => "Consent",
        "enum" => ["source_collected", "anonymize"],
        "default" => "source_collected",
        "description" =>
          "source_collected: the source's collector obtained consent; anonymize drops identities and keeps " <>
            "events for aggregates"
      },
      "rename" => %{
        "type" => "object",
        "title" => "Rename events",
        "additionalProperties" => %{"type" => "string", "minLength" => 1, "maxLength" => 200},
        "description" => "source event name => Ket event name"
      },
      "include" => %{
        "type" => "array",
        "title" => "Only these events",
        "items" => %{"type" => "string", "minLength" => 1, "maxLength" => 200},
        "maxItems" => 500
      },
      "exclude" => %{
        "type" => "array",
        "title" => "Skip these events",
        "items" => %{"type" => "string", "minLength" => 1, "maxLength" => 200},
        "maxItems" => 500
      }
    }

  @doc "The env an install's events land in: its own, else its `env_id` setting."
  @spec env_id(Ket.Integrations.Kind.install()) :: {:ok, String.t()} | {:error, String.t()}
  def env_id(inst) do
    case inst.env_id || inst.config["env_id"] do
      "env_" <> _ = env -> {:ok, env}
      _ -> {:error, "set the environment the events land in (env_id)"}
    end
  end

  @doc "The event uuid of source record `source_id` of install `int_id`: UUIDv8 of SHA-256 (12 §9.3)."
  @spec uuid(String.t(), String.t()) :: String.t()
  def uuid(int_id, source_id) do
    <<a::48, _::4, b::12, _::2, c::62, _::binary>> =
      :crypto.hash(:sha256, ["ket:imp:v1", int_id, 0, source_id])

    {:ok, u} = Ecto.UUID.load(<<a::48, 8::4, b::12, 2::2, c::62>>)
    u
  end

  @doc """
  Writes `events` (`{source_id, event}` with `event` a 02 §5.2 JSON event map) of install `inst` in `mode`
  (`:live` or `:backfill`): rules, consent, ids and marking, the `prefer_sdk` dedupe (live), then
  `Ket.Ingest.ingest_internal/3` in batches of 1000. `{:ok, stats}` (`read`, `written`, `rejected`, `deduped`,
  `skipped`) or `{:error, message}` when ingest refused a batch (nothing after it was written).
  """
  @spec write(Ket.Integrations.Kind.install(), [{String.t(), map()}], :live | :backfill) ::
          {:ok, map()} | {:error, String.t()}
  def write(inst, events, mode) when mode in [:live, :backfill] do
    with {:ok, env_id} <- env_id(inst) do
      read = length(events)
      mapped = for {sid, ev} <- events, e <- [map(inst, sid, ev)], e != nil, do: e
      {kept, deduped} = dedupe(inst, env_id, mapped, mode)
      stats = %{"read" => read, "skipped" => read - length(mapped), "deduped" => deduped}

      kept
      |> Enum.chunk_every(@batch)
      |> Enum.reduce_while(
        {:ok, Map.merge(stats, %{"written" => 0, "rejected" => 0})},
        &chunk(inst, env_id, mode, &1, &2)
      )
    end
  end

  defp chunk(inst, env_id, mode, events, {:ok, st}) do
    case ingest(inst, env_id, events, mode) do
      {:ok, r} ->
        st = %{st | "written" => st["written"] + (r[:accepted] || 0)}
        {:cont, {:ok, %{st | "rejected" => st["rejected"] + length(r[:rejected] || [])}}}

      {:error, %Ket.Error{message: m}} ->
        {:halt, {:error, "ingest refused the batch: #{m}"}}
    end
  end

  defp ingest(inst, env_id, chunk, mode) do
    Ket.Ingest.ingest_internal(env_id, %{"events" => chunk},
      historical: mode == :backfill,
      trust_timestamps: true,
      source: "import:" <> inst.kind,
      sender: %{type: "imports", ids: [inst.id]}
    )
  end

  defp dedupe(%{config: %{"overlap" => "prefer_sdk"}}, env_id, events, :live),
    do: Dedupe.drop(env_id, events)

  defp dedupe(_inst, _env_id, events, _mode), do: {events, 0}

  # one source record as the Ket event, or nil when the rules skip it
  defp map(inst, sid, ev) do
    name = ev["event"]
    cfg = inst.config

    if is_binary(name) and keep?(name, cfg) do
      props =
        Map.merge(if(is_map(ev["properties"]), do: ev["properties"], else: %{}), %{
          "$import_integration" => inst.id,
          "$import_id" => sid
        })

      ev = %{
        ev
        | "event" => Map.get(cfg["rename"] || %{}, name, name)
      }

      ev
      |> Map.merge(%{"uuid" => event_uuid(inst, sid), "properties" => props})
      |> consent(cfg["consent_basis"], name)
    end
  end

  # a peer's events keep the uuid they have there (21 §9.2), so what it also pushed or another install synced dedupes
  defp event_uuid(%{kind: "ket"}, sid), do: sid
  defp event_uuid(inst, sid), do: uuid(inst.id, sid)

  defp keep?(name, cfg) do
    include = cfg["include"] || []

    name not in (cfg["exclude"] || []) and
      (include == [] or name in include or name in @identity)
  end

  # stable per browser/person keys that would re-link anonymized events (the env's PII rules still run at ingest)
  @anon_drop_props ~w($device_id $session_id $window_id $user_id $ip $anon_distinct_id $groups distinct_id)

  # anonymize: no identity, session or person properties; identity events have nothing left to say
  defp consent(_ev, "anonymize", name) when name in @identity, do: nil

  defp consent(ev, "anonymize", _name) do
    ev
    |> Map.drop(~w(app_user_id set set_once unset session_id groups))
    |> Map.update!("properties", &Map.drop(&1, @anon_drop_props))
    |> Map.put("anonymous_id", "anonymized:" <> ev["uuid"])
  end

  defp consent(ev, _basis, _name), do: ev

  @doc """
  The primary analytics source of an env target (12 §9.4, env setting `primary_source` of `ingest.update_settings`)
  as `Ket.Query.Ctx` takes it: nil (count every event) when it is `all`, or when it is `sdk` (the default) and no
  event import applies to the env, so envs without imports keep their rollups.
  """
  @spec primary_source(%{required(:env) => map(), optional(atom()) => term()}) :: String.t() | nil
  def primary_source(%{env: env} = target) do
    case (Map.get(env, :settings) || %{})["primary_source"] do
      "all" ->
        nil

      s when s in [nil, "sdk"] ->
        if Integrations.any_enabled?(target, @event_kinds), do: "sdk"

      s ->
        s
    end
  end
end
