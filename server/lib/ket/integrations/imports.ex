defmodule Ket.Integrations.Imports do
  @moduledoc """
  The analytics import framework (12 §9, R-30 (6), #243): what every event-source kind (`posthog`, `umami`,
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
  `primary_source/1` is the env setting insights read (12 §9.4), `query_opts/2` what an insight Op passes on.

  **Polling kinds** (`poll_ms/1`, #244, #245) share `poll_properties/1`, the lag and freshness of their last poll
  (`lag_ms/3`, `freshness/3`) and `unseen/2`, which leaves out what an overlapping read already stored. **Aggregate
  kinds** (`aggregate_kinds/0`, and a Matomo install whose Visits Log is off) have no events: their numbers are in
  `imported_aggregates` (`Ket.Integrations.Imports.Aggregates`).
  """
  alias Ket.Integrations
  alias Ket.Integrations.Imports.Dedupe
  alias Ket.Integrations.Integration
  alias Ket.Integrations.Kinds

  import Ecto.Query, only: [from: 2]

  # not `ket`: what a peer collected counts like the env's own events (nobody collected it twice)
  @event_kinds ~w(posthog umami matomo)
  @zaraz "import:cloudflare_zaraz"
  @aggregate_kinds ~w(plausible)
  @batch 1000
  @identity ~w($identify $create_alias $set)

  @doc "The kinds that import raw events (`events.source = import:<kind>`)."
  @spec event_kinds() :: [String.t()]
  def event_kinds, do: @event_kinds

  @doc "The kinds that import aggregates only (`imported_aggregates`, no events, no users)."
  @spec aggregate_kinds() :: [String.t()]
  def aggregate_kinds, do: @aggregate_kinds

  @doc """
  The settings every polling kind shares; `d` has the defaults `poll_s`, `min_poll_s` and `request_ms`.
  """
  @spec poll_properties(map()) :: map()
  def poll_properties(d),
    do: %{
      "poll_interval_s" => %{
        "type" => "integer",
        "minimum" => d.min_poll_s,
        "maximum" => 86_400,
        "default" => d.poll_s,
        "title" => "Poll every (seconds)"
      },
      "request_interval_ms" => %{
        "type" => "integer",
        "minimum" => 0,
        "maximum" => 60_000,
        "default" => d.request_ms,
        "title" => "Pause between requests (ms)",
        "description" =>
          "Of one credential on this node, shared by the live poll, a backfill and other imports"
      },
      "timeout_s" => %{
        "type" => "integer",
        "minimum" => 1,
        "maximum" => 600,
        "default" => 60,
        "title" => "Request timeout (seconds)"
      },
      "max_body_mb" => %{
        "type" => "integer",
        "minimum" => 1,
        "maximum" => 1024,
        "default" => 128,
        "title" => "Largest answer (MiB)"
      }
    }

  @doc "The setting of a kind whose live poll reads whole days: how far it reaches back after an outage."
  @spec catch_up_property() :: map()
  def catch_up_property,
    do: %{
      "catch_up_days" => %{
        "type" => "integer",
        "minimum" => 1,
        "maximum" => 366,
        "default" => 31,
        "title" => "Catch up (days)",
        "description" => "How far the first poll after an outage goes back; backfill older days"
      }
    }

  @doc "The first day a live poll reads: the day before `day` (the last one a poll reached), within `catch_up_days`."
  @spec catch_up(map(), Date.t(), Date.t()) :: Date.t()
  def catch_up(config, day, today) do
    oldest = Date.add(today, -(config["catch_up_days"] || 31))
    Enum.max([Enum.min([day, Date.add(today, -1)], Date), oldest], Date)
  end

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
        "enum" => ["source_collected", "source_collected_marketing", "anonymize"],
        "default" => "source_collected",
        "description" =>
          "source_collected: the source's collector obtained consent to analytics, so campaign tags (utm_*) are " <>
            "dropped; source_collected_marketing: to marketing too, so they are kept; anonymize drops " <>
            "identities and keeps events for aggregates"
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

  @doc "`invalid_input` when an analytics import has no environment: every poll would fail (`create/3`, `update/3`)."
  @spec placed(String.t(), String.t() | nil, map()) :: :ok | {:error, Ket.Error.t()}
  def placed(kind, env_id, config) when kind in @event_kinds or kind in @aggregate_kinds do
    case env_id(%{env_id: env_id, config: config}) do
      {:ok, _} ->
        :ok

      _ ->
        {:error,
         Ket.Error.new(
           :invalid_input,
           "#{title(kind)} data lands in one environment and none is set: create the integration in an " <>
             "environment (env_id), or set env_id in its config",
           %{reason: "env_required"}
         )}
    end
  end

  def placed(_kind, _env_id, _config), do: :ok

  @doc "The event uuid of source record `source_id` of install `int_id`: UUIDv8 of SHA-256 (12 §9.3)."
  @spec uuid(String.t(), String.t()) :: String.t()
  def uuid(int_id, source_id) do
    <<a::48, _::4, b::12, _::2, c::62, _::binary>> =
      :crypto.hash(:sha256, ["ket:imp:v1", int_id, 0, source_id])

    {:ok, u} = Ecto.UUID.load(<<a::48, 8::4, b::12, 2::2, c::62>>)
    u
  end

  @doc """
  The session id of the source's visit `visit_id` that started at `start_ms`: UUIDv7-shaped, because a session row's
  day is the time in its id (02 §7.4), with bits of the install and visit ids, so every read builds the same one.
  """
  @spec session_id(String.t(), String.t(), non_neg_integer()) :: String.t()
  def session_id(int_id, visit_id, start_ms) do
    <<a::12, b::62, _::bitstring>> =
      :crypto.hash(:sha256, ["ket:imp:session", int_id, 0, visit_id])

    {:ok, u} = Ecto.UUID.load(<<start_ms::48, 7::4, a::12, 2::2, b::62>>)
    u
  end

  @doc """
  The events of `events` (`{source_id, event}`) the env does not have yet: an overlapping poll re-reads minutes it
  already imported, and hourly rollups count a repeated insert twice until the uuid dedupe runs. An error when that
  cannot be known (the read fails, or a live poll finds this node's analytics writes a whole poll behind): the poll
  then fails with its cursor where it was, so the next one reads the same time again and nothing is lost.
  """
  @spec unseen(Ket.Integrations.Kind.install(), [{String.t(), map()}], :live | :backfill) ::
          {:ok, [{String.t(), map()}]} | {:error, String.t()}
  def unseen(_inst, [], _mode), do: {:ok, []}

  def unseen(inst, events, mode) do
    ids = for {sid, ev} <- events, do: {uuid(inst.id, sid), ev["ts"]}

    with {:ok, env} <- env_id(inst),
         :ok <- flushed(inst, mode, Ket.Ingest.flush_lag_ms()),
         {:ok, stored} <- Dedupe.stored(env, ids) do
      {:ok, Enum.reject(events, fn {sid, _} -> MapSet.member?(stored, uuid(inst.id, sid)) end)}
    end
  end

  @doc false
  # what the poll before this one wrote must be readable, or it counts as unseen
  def flushed(_inst, :backfill, _lag), do: :ok

  def flushed(inst, :live, lag) do
    {:ok, mod} = Kinds.fetch(inst.kind)

    if lag < mod.poll_ms(inst.config),
      do: :ok,
      else:
        {:error,
         "the import waits: writes to the analytics database are #{div(lag, 1000)} s behind; check that it is up " <>
           "and keeps pace"}
  end

  @doc "Whether kind module `mod` polls by itself."
  @spec polls?(module()) :: boolean()
  def polls?(mod), do: Code.ensure_loaded?(mod) and function_exported?(mod, :poll_ms, 1)

  @doc "How often install `i` of `mod` polls, in ms; nil for a kind that does not."
  @spec poll_ms(module(), map()) :: pos_integer() | nil
  def poll_ms(mod, i), do: if(polls?(mod), do: mod.poll_ms(i.config || %{}))

  @doc "Milliseconds since the last complete poll of a polling install; nil before the first, or when it does not poll."
  @spec lag_ms(module(), map(), non_neg_integer()) :: non_neg_integer() | nil
  def lag_ms(mod, i, now \\ System.system_time(:millisecond)) do
    at = (i.cursor || %{})["polled_at"]
    if polls?(mod) and is_integer(at), do: max(now - at, 0)
  end

  @doc """
  The freshness of a polling install (12 §9.6): `{:degraded, message}` when its last poll failed (the cursor's
  `error`), its kind reports a limit (`degraded`), or its last complete poll (before the first one: its creation) is
  older than 3 × its interval, else `:ok`; `:skip` for other kinds.
  The age of the poll counts, not of the newest event: a quiet site is not a broken import.
  """
  @spec freshness(module(), map(), non_neg_integer()) :: :ok | :skip | {:degraded, String.t()}
  def freshness(mod, i, now \\ System.system_time(:millisecond)) do
    case {poll_ms(mod, i), i.cursor || %{}} do
      {nil, _} -> :skip
      {_, %{"error" => e}} when is_binary(e) -> {:degraded, "the last poll failed: " <> e}
      {_, %{"degraded" => why}} when is_binary(why) -> {:degraded, why}
      {every, _} -> age(lag_ms(mod, i, now), since_added(i, now), every)
    end
  end

  defp since_added(i, now), do: now - DateTime.to_unix(i.inserted_at, :millisecond)

  defp age(nil, since_added, every) when since_added > 3 * every,
    do:
      {:degraded,
       "no poll has finished in the #{div(since_added, 1000)} s since the integration was added; see the runs " <>
         "for the error"}

  defp age(lag, _since_added, every) when is_integer(lag) and lag > 3 * every,
    do:
      {:degraded,
       "the last complete poll is #{div(lag, 1000)} s old (limit #{div(3 * every, 1000)} s); see the runs for the error"}

  defp age(_lag, _since_added, _every), do: :ok

  @doc "The screen properties of a source's `1920x1080`."
  @spec screen(term()) :: map()
  def screen(s) do
    case is_binary(s) and Regex.run(~r/\A(\d{1,5})x(\d{1,5})\z/, s) do
      [_, w, h] ->
        %{"$screen_width" => String.to_integer(w), "$screen_height" => String.to_integer(h)}

      _ ->
        %{}
    end
  end

  @doc "The `from`/`to` of a backfill's params in ms (`to` defaults to now)."
  @spec window(map()) :: {:ok, integer(), integer()} | {:error, String.t()}
  def window(%{"from" => from} = p) when is_binary(from) do
    to = if is_binary(p["to"]), do: iso_ms(p["to"]), else: System.system_time(:millisecond)

    case iso_ms(from) do
      f when is_integer(f) and is_integer(to) and f < to -> {:ok, f, to}
      _ -> {:error, "from and to must be ISO 8601 times, from before to"}
    end
  end

  def window(_), do: {:error, "a backfill needs from"}

  defp iso_ms(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> DateTime.to_unix(dt, :millisecond)
      _ -> nil
    end
  end

  @doc "The cursor's backfill state when it is an unfinished backfill of the same window, else `init` for this one."
  @spec resume(map() | nil, map(), map()) :: map()
  def resume(cursor, params, init) do
    window = Map.take(params, ~w(from to))

    case (cursor || %{})["backfill"] do
      %{"window" => ^window} = st when not is_map_key(st, "done") -> st
      _ -> Map.put(init, "window", window)
    end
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

  # a recorded state (bit 14) with analytics and marketing: ingest keeps the campaign tags and click ids
  defp consent(ev, "source_collected_marketing", _name), do: Map.put(ev, "consent", 0x4003)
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
        if Integrations.any_enabled?(target, @event_kinds) or zaraz?(target),
          do: "sdk"

      s ->
        s
    end
  end

  # Zaraz events come from a Logpush job (28 §19.5), not from an install; Ket.Cloudflare depends on this context
  defp zaraz?(%{env: env} = target) do
    env_id = target[:env_id] || env.id

    Ket.Repo.exists?(
      from(j in "cloudflare_logpush_jobs",
        where:
          j.env_id == type(^env_id, ^Integration.__schema__(:type, :env_id)) and
            j.dataset == "zaraz_events"
      )
    )
  end

  @doc """
  What an insight Op passes to `Ket.Insights` about sources: `primary_source` (`primary_source/1`) and `aggregate`,
  set when the query's `source` (else the primary one) has aggregates only.
  """
  @spec query_opts(map(), String.t() | nil) :: keyword()
  def query_opts(target, source \\ nil) do
    primary = primary_source(target)
    [primary_source: primary, aggregate: aggregate(target, source || primary)]
  end

  # `%{ids, kind, name}` of the aggregate-only installs a source names. What was imported stays readable: a disabled
  # install counts, a deleted one while nothing of its kind replaced it. The enabled ones decide what the source is.
  defp aggregate(target, "int_" <> _ = id), do: aggregate_of(target, &(&1.id == id))
  defp aggregate(target, "import:" <> kind), do: aggregate_of(target, &(&1.kind == kind))
  defp aggregate(_target, _source), do: nil

  defp aggregate_of(target, match?) do
    installs =
      target |> installs() |> Enum.filter(match?) |> prefer(&is_nil(&1.deleted_at))

    if installs != [] and installs |> prefer(& &1.enabled) |> Enum.all?(&aggregate?/1) do
      installs = Enum.filter(installs, &aggregate?/1)

      %{
        ids: Enum.map(installs, & &1.id),
        kind: hd(installs).kind,
        name: Enum.map_join(installs, ", ", & &1.name)
      }
    end
  end

  # the ones that match, or all when none does
  defp prefer(list, match?) do
    case Enum.filter(list, match?) do
      [] -> list
      some -> some
    end
  end

  defp installs(target), do: Integrations.installed(target, @event_kinds ++ @aggregate_kinds)

  @doc "Whether install `i` only has aggregates: an aggregate kind, or Matomo while its Visits Log is off."
  @spec aggregate?(map()) :: boolean()
  def aggregate?(i),
    do: i.kind in @aggregate_kinds or (i.cursor || %{})["mode"] == "aggregates"

  @doc """
  The analytics sources of an env target a query can count (`insights.sources`): Ket's SDK, everything, each import
  kind and each install (a disabled one too: its history stays), with `aggregate_only`, the install's status and
  which one is the primary source.
  """
  @spec sources(map()) :: [map()]
  def sources(target) do
    installs = target |> installs() |> Enum.filter(&is_nil(&1.deleted_at))
    primary = primary_source(target) || "all"
    kinds = installs |> Enum.map(& &1.kind) |> Enum.uniq()

    builtin =
      for {id, name} <- [{"sdk", "Ket SDK"}, {"all", "All sources"}],
          do: source(id, name, nil, false, nil, primary)

    by_kind =
      for k <- kinds, of = installs |> Enum.filter(&(&1.kind == k)) |> prefer(& &1.enabled) do
        source("import:" <> k, title(k), k, Enum.all?(of, &aggregate?/1), nil, primary)
      end

    zaraz =
      if zaraz?(target),
        do: [source(@zaraz, "Cloudflare Zaraz", "cloudflare", false, nil, primary)],
        else: []

    builtin ++
      by_kind ++
      zaraz ++
      for(i <- installs, do: source(i.id, i.name, i.kind, aggregate?(i), status(i), primary))
  end

  defp status(%{enabled: false}), do: :disabled
  defp status(i), do: i.status

  defp source(id, name, kind, aggregate, status, primary),
    do: %{
      source: id,
      name: name,
      kind: kind,
      aggregate_only: aggregate,
      status: status && to_string(status),
      primary: id == primary
    }

  defp title(kind) do
    case Kinds.fetch(kind) do
      {:ok, mod} -> mod.meta().title
      _ -> kind
    end
  end
end
