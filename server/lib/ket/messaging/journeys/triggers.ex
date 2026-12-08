defmodule Ket.Messaging.Journeys.Triggers do
  @moduledoc """
  Trigger intake (05 §11.2): `Ket.Ingest.FanOut.after_ack/2` hands every accepted batch here (`config :ket,
  Ket.Ingest.FanOut, journeys: __MODULE__`; never `/import` batches). Per env a cached index (10 s, dropped on this
  node by `invalidate/1` on publish, pause, resume and archive) holds the event names that start a live journey or
  that a `wait_until`, `exit_on` or `goal` of any non-archived journey version watches; only events with those names
  cost anything more than a map lookup. For each such event of a user, in order: waiting enrollments move on, goals
  and exits apply (`Ket.Messaging.Journeys.Engine.on_event/4`), then live journeys whose trigger matches enroll the
  user (`$cohort_entered` / `$cohort_exited` match their `$cohort`; an `event` trigger's `where` KEX sees `event.*`
  and the user). The enrollment id derives from the journey and the event uuid, so a re-delivered event enrolls once.

  Events of anonymous users enroll under their anonymous `usr_` id (no `$journey_step` events then). An unverified
  event (a claimed app user id, with the env requiring verified identity, 01 §4.7) changes nothing.
  """
  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ket.Messaging.{Journey, JourneyVersion}
  alias Ket.Messaging.Journeys.Engine
  alias Ket.Repo

  @cache :ket_journey_triggers
  @ttl_ms 10_000

  @doc "Per-node children: the index cache."
  def child_specs, do: [Supervisor.child_spec({Cachex, [@cache, []]}, id: @cache)]

  @doc "Drops `env_id`'s index on this node (other nodes reload within #{@ttl_ms} ms)."
  @spec invalidate(String.t()) :: :ok
  def invalidate(env_id) do
    Cachex.del(@cache, env_id)
    :ok
  rescue
    _ -> :ok
  end

  @doc "The `Ket.Ingest.FanOut` hook: matches a batch's events against the env's journeys."
  @spec handle(map(), [tuple()]) :: :ok
  def handle(%{import?: true}, _rows), do: :ok

  def handle(ctx, rows) do
    idx = index(ctx.env_id)

    if MapSet.size(idx.names) > 0 do
      strict? = ctx[:key_kind] != :sk and Ket.Keys.require_verified_identity?(ctx.env_id)

      for row <- rows,
          ev = event(row),
          MapSet.member?(idx.names, ev["name"]),
          not (strict? and ev["app"] != nil and not ev["verified"]),
          do: process(ctx.env_id, idx, ev)
    end

    :ok
  rescue
    e ->
      Logger.error("journey triggers: #{Exception.message(e)}")
      :ok
  end

  defp process(env_id, idx, ev) do
    case user(env_id, ev) do
      nil ->
        :ok

      usr ->
        Engine.on_event(env_id, usr, ev, idx)
        start(env_id, usr, ev, Map.get(idx.starts, ev["name"], []))
    end
  rescue
    e -> Logger.warning("journey triggers: event #{ev["name"]} failed: #{Exception.message(e)}")
  end

  defp start(env_id, usr, ev, journeys) do
    for {jid, version, trigger} <- journeys, trigger?(trigger, ev) do
      with %Journey{status: "live"} = j <- Repo.get(Journey, jid),
           %JourneyVersion{} = v <- Repo.get_by(JourneyVersion, journey_id: jid, version: version),
           event = Map.take(ev, ~w(name ts props)),
           who = %{user_id: usr, app_user_id: ev["app"], vars: %{}, event: event},
           true <- Engine.matches?(trigger["where"], env_id, who, nil) do
        Engine.enroll(j, v, %{user_id: usr, app_user_id: ev["app"]},
          event: event,
          id: Ket.ID.encode("enr", Ecto.UUID.dump!(Engine.uuid([jid, ev["uuid"]])))
        )
      end
    end
  end

  defp trigger?(%{"type" => "event"}, _ev), do: true

  defp trigger?(%{"type" => t, "cohort" => c}, ev) when t in ~w(cohort_entered cohort_exited),
    do: ev["props"]["$cohort"] == c

  defp trigger?(_, _), do: false

  defp user(env_id, %{"app" => app}) when is_binary(app),
    do: Ket.ID.derive_user(env_id, :app_user, app)

  defp user(env_id, %{"anon" => anon}) when is_binary(anon),
    do: Ket.ID.derive_user(env_id, :anonymous, anon)

  defp user(_, _), do: nil

  # the WAL form `{name, ts, anon, app, session, client, consent, uuid, props, set, set_once, unset, groups,
  # verified}` (`Ket.Ingest`), or `{event, columns}`
  defp event({ev, %{}}), do: event(ev)

  defp event(ev) when is_tuple(ev) and tuple_size(ev) >= 14 do
    %{
      "name" => elem(ev, 0),
      "ts" => elem(ev, 1),
      "anon" => elem(ev, 2),
      "app" => elem(ev, 3),
      "uuid" => uuid(elem(ev, 7)),
      "props" => props(elem(ev, 8)),
      "verified" => elem(ev, 13) == true
    }
  end

  defp event(_), do: %{"name" => nil}

  defp uuid(<<_::128>> = bin), do: Ecto.UUID.load!(bin)
  defp uuid(s) when is_binary(s), do: s
  defp uuid(_), do: Ecto.UUID.generate()

  defp props(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, %{} = m} -> m
      _ -> %{}
    end
  end

  defp props(%{} = m), do: m
  defp props(_), do: %{}

  # --- the index ----------------------------------------------------------------------------------------------------

  @doc """
  The env's trigger index: `names` (every watched event name), `starts` (name -> `[{journey_id, version,
  trigger}]` of live journeys), `exits` and `goals` (`{journey_id, version}` -> exit names / the goal).
  """
  @spec index(String.t()) :: map()
  def index(env_id) do
    case Cachex.get(@cache, env_id) do
      {:ok, nil} ->
        idx = build(env_id)
        Cachex.put(@cache, env_id, idx, expire: @ttl_ms)
        idx

      {:ok, idx} ->
        idx

      _ ->
        build(env_id)
    end
  rescue
    _ -> build(env_id)
  end

  defp build(env_id) do
    rows =
      Repo.all(
        from(j in Journey,
          join: v in JourneyVersion,
          on: v.journey_id == j.id,
          where: j.env_id == ^env_id and j.status != "archived" and is_nil(j.deleted_at),
          select: {j.id, j.status, j.live_version, v.version, v.compiled}
        )
      )

    Enum.reduce(rows, %{names: MapSet.new(), starts: %{}, exits: %{}, goals: %{}}, &add/2)
  end

  defp add({jid, status, live, version, compiled}, idx) do
    ev = compiled["events"] || %{}
    key = {jid, version}

    live? = status == "live" and live == version
    entry = {jid, version, compiled["trigger"]}
    started = if live?, do: ev["start"] || [], else: []

    starts =
      Enum.reduce(started, idx.starts, fn n, acc -> Map.update(acc, n, [entry], &[entry | &1]) end)

    names =
      [ev["wait"], ev["exit"], ev["goal"], started]
      |> Enum.flat_map(&List.wrap/1)
      |> Enum.into(idx.names)

    %{
      idx
      | names: names,
        starts: starts,
        exits: Map.put(idx.exits, key, ev["exit"] || []),
        goals: Map.put(idx.goals, key, compiled["goal"])
    }
  end
end
