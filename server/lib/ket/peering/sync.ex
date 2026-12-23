defmodule Ket.Peering.Sync do
  @moduledoc """
  Copies what a peer shares into environments of this instance (21 §9.2): the import runs of a `ket` integration.
  Its setting `sync` lists the mappings: `remote_env`, `env_id` (here; default the integration's own environment),
  `kinds` (default all the share gives), and `continuous` (default true; false: only backfills).

    * **sync** (every `interval_s`): per mapping and kind the pages of `peering.export` from the last position minus
      `KET_PEERING_SYNC_OVERLAP_S` to now. Then the peer's erasures (`Ket.Peering.Erasures`), and every `KET_PEERING_RECONCILE_H` the hourly counts of the last
      `KET_PEERING_RECONCILE_DAYS` days: an hour that differs is pulled again, once per remote count (a row this
      instance refused would otherwise come back every day). The hours this run pulled wait for the next reconcile:
      their rows may not be in the tables yet. The first run reconciles too, so a new mapping starts
      with those days; what is older is a backfill.
    * **backfill** (`integrations.backfill`): the range day by day, newest first. A run that stopped continues where
      it was when it is started again with the same range.

  Written through the import pipeline: events with `source = import:ket` and `$import_integration`, their uuid kept
  and checked against the environment first, telemetry with `source = peer:<name>` (`Ket.Otel.Import`), users as
  `$set` events. User ids are derived here from the distinct ids. Positions live in the integration's cursor.
  """
  alias Ket.{Analytics, Error, Integrations, Tenancy}
  alias Ket.Ingest.Portable
  alias Ket.Integrations.Imports
  alias Ket.Otel.Forward.Item
  alias Ket.Otel.Import
  alias Ket.Peering.{Client, Erasures, Export, Instance, Peers, Remote, Rows}

  @hour 3_600_000
  @day 86_400_000
  @otel %{"traces" => :otel_span, "logs" => :otel_log, "metrics" => :otel_metric}
  @zero %{"read" => 0, "written" => 0, "deduped" => 0, "rejected" => 0}
  # waits for the share's export rate per page before the run gives up until the next one
  @tries 10

  @doc "One import run (`Ket.Integrations.Kind` `sync/3`)."
  @spec run(Remote.inst(), map(), keyword()) :: {:ok, map(), map()} | {:error, String.t()}
  def run(inst, %{kind: kind, params: params, cursor: cursor}, _opts \\ []) do
    st = %{inst: inst, cursor: cursor || %{}, stats: @zero, errors: [], now: now(), pulled: %{}}

    with {:ok, maps} <- mappings(inst) do
      st = if kind == :backfill, do: backfill(st, maps, params), else: continuous(st, maps)

      case Enum.reverse(st.errors) do
        [] ->
          {:ok, st.stats, st.cursor}

        errors ->
          # what other mappings did is kept
          Integrations.save_cursor(inst.id, st.cursor)
          {:error, errors |> Enum.uniq() |> Enum.join("; ")}
      end
    end
  end

  @doc "The checked `sync` mappings of `inst`: `[%{env, remote, kinds, continuous}]`."
  @spec mappings(Remote.inst()) :: {:ok, [map()]} | {:error, String.t()}
  def mappings(inst) do
    given = with %{hello: %{"share" => %{"data_kinds" => kinds}}} <- Peers.get(inst.id), do: kinds
    # without `kinds`: what the share gives
    kinds =
      if is_list(given), do: Enum.filter(Export.kinds(), &(&1 in given)), else: Export.kinds()

    (inst.config["sync"] || [])
    |> Enum.reduce_while({:ok, []}, fn m, {:ok, acc} ->
      with {:ok, env} <- local(inst, m["env_id"] || inst.env_id),
           {:ok, remote} <- Remote.env(inst, m["remote_env"]) do
        map = %{
          env: env,
          remote: remote,
          kinds: m["kinds"] || kinds,
          continuous: m["continuous"] != false
        }

        {:cont, {:ok, [map | acc]}}
      else
        {:error, %Error{message: msg}} -> {:halt, {:error, msg}}
        {:error, msg} -> {:halt, {:error, msg}}
      end
    end)
    |> case do
      {:ok, maps} -> {:ok, Enum.reverse(maps)}
      error -> error
    end
  end

  # the install's own reach: its org, and its project or environment when it has one
  defp local(inst, env_id) do
    with id when is_binary(id) <- env_id,
         %{} = env <- Tenancy.get_environment(id),
         %{} = project <- Tenancy.get_project(env.project_id),
         true <- project.org_id == inst.org_id and inst.project_id in [nil, project.id] do
      {:ok, env}
    else
      _ ->
        {:error,
         "sync: env_id must be an environment this integration covers (#{inspect(env_id)} is not); set it with integrations.update"}
    end
  end

  # --- continuous ---------------------------------------------------------------------------------------------------

  defp continuous(st, maps) do
    maps = Enum.filter(maps, & &1.continuous)
    st = for(m <- maps, k <- m.kinds, do: {m, k}) |> Enum.reduce(st, &pull/2)
    st = Enum.reduce(maps, st, &erasures/2)
    st = if reconcile_due?(st), do: reconcile(st, maps), else: st
    %{st | cursor: Map.put(st.cursor, "pulled_at", st.now)}
  end

  defp pull({m, kind}, st) do
    key = key(m, kind)
    at = get_in(st.cursor, ["at", key])
    from = (at || st.now) - Instance.setting(:peering_sync_overlap_s) * 1000
    st = put_in(st.pulled[key], from)

    case pages(st, m, kind, {from, st.now}, :live, &at(&1, key, &2)) do
      {:ok, st} -> at(st, key, st.now)
      {:error, msg, st} -> failed(st, m, kind, msg)
    end
  end

  # saved per page: a run that is cut off continues
  defp at(st, key, ms) do
    cursor = Map.update(st.cursor, "at", %{key => ms}, &Map.put(&1, key, max(ms, &1[key] || 0)))
    Integrations.save_cursor(st.inst.id, cursor)
    %{st | cursor: cursor}
  end

  defp erasures(m, st) do
    case Erasures.pull(st.inst, m, st.cursor) do
      {:ok, cursor} -> %{st | cursor: cursor}
      {:error, msg, cursor} -> failed(%{st | cursor: cursor}, m, "erasures", msg)
    end
  end

  defp key(m, kind), do: "#{m.remote}:#{m.env.id}:#{kind}"

  defp failed(st, m, kind, msg),
    do: %{st | errors: ["#{kind} of #{m.remote}: #{msg}" | st.errors]}

  # --- reconcile ----------------------------------------------------------------------------------------------------

  defp reconcile_due?(st) do
    last = st.cursor["reconciled_at"]
    every = Instance.setting(:peering_reconcile_h) * @hour
    is_nil(last) or st.now - last >= every
  end

  defp reconcile(st, maps) do
    # the hours of the overlap are still being pulled
    to = div(st.now - Instance.setting(:peering_sync_overlap_s) * 1000, @hour) * @hour
    from = to - Instance.setting(:peering_reconcile_days) * @day

    st =
      for(m <- maps, k <- m.kinds -- ["users"], do: {m, k})
      |> Enum.reduce(st, &reconcile_kind(&1, &2, {from, to}))

    %{st | cursor: Map.put(st.cursor, "reconciled_at", st.now)}
  end

  defp reconcile_kind({m, kind}, st, {from, to}) do
    # what this run pulled is still on its way through the WAL: counted now it would look missing and come twice
    to = min(to, div(st.pulled[key(m, kind)], @hour) * @hour)
    if to > from, do: compare({m, kind}, st, {from, to}), else: st
  end

  defp compare({m, kind}, st, {from, to}) do
    key = key(m, kind)
    body = %{env_id: m.remote, kind: kind, from: from, to: to, counts: true}

    with {:ok, %{"hours" => hours}} when is_list(hours) <- export(st.inst, body),
         {:ok, here} <- count(st.inst, m, kind, {from, to}) do
      seen = get_in(st.cursor, ["seen", key]) || %{}

      hours =
        for %{"hour" => h, "rows" => n} <- hours,
            is_integer(h) and is_integer(n),
            n != Map.get(here, h, 0) and n != seen[to_string(h)],
            do: {h, n}

      Enum.reduce(hours, st, &repull(&1, &2, {m, kind, key}))
    else
      {:error, %Error{message: msg}} -> failed(st, m, kind, msg)
      _ -> failed(st, m, kind, "the peer answered no hourly counts")
    end
  end

  defp repull({hour, n}, st, {m, kind, key}) do
    case pages(st, m, kind, {hour, hour + @hour}, :backfill, fn st, _ -> st end) do
      {:ok, st} ->
        old = st.now - (Instance.setting(:peering_reconcile_days) + 1) * @day

        seen =
          (get_in(st.cursor, ["seen", key]) || %{})
          |> Map.reject(fn {h, _} -> String.to_integer(h) < old end)
          |> Map.put(to_string(hour), n)

        %{st | cursor: Map.update(st.cursor, "seen", %{key => seen}, &Map.put(&1, key, seen))}

      {:error, msg, st} ->
        failed(st, m, kind, msg)
    end
  end

  # the rows this integration wrote, per hour
  defp count(inst, m, kind, {from, to}) do
    {cond, params} = Erasures.synced(kind, inst)
    Export.count_hours([], Analytics.database(), kind, cond, {m.env.id, from, to}, params)
  end

  # --- backfill -----------------------------------------------------------------------------------------------------

  defp backfill(st, maps, params) do
    with {:ok, from} <- time(params["from"]),
         {:ok, to} <-
           time(params["to"] || DateTime.to_iso8601(DateTime.from_unix!(st.now, :millisecond))) do
      wanted = params["signals"]
      id = "#{from}:#{params["to"] && to}:#{wanted && Enum.join(wanted, ",")}"
      saved = st.cursor["backfill"] || %{}
      # the same range again: the end stays, the days done are skipped
      job = if saved["id"] == id, do: saved, else: %{"id" => id, "to" => to, "days" => %{}}
      st = %{st | cursor: Map.put(st.cursor, "backfill", job)}

      st =
        for(m <- maps, k <- m.kinds, wanted == nil or k in wanted, do: {m, k})
        |> Enum.reduce(st, &backfill_kind(&1, &2, from))

      if st.errors == [], do: %{st | cursor: Map.delete(st.cursor, "backfill")}, else: st
    else
      _ -> %{st | errors: ["from and to must be ISO 8601 times"]}
    end
  end

  defp backfill_kind({m, kind}, st, from) do
    key = key(m, kind)
    job = st.cursor["backfill"]
    # everything from here on is done
    to = job["days"][key] || job["to"]
    backfill_days(st, {m, kind, key}, from, to)
  end

  defp backfill_days(st, _what, from, to) when to <= from, do: st

  defp backfill_days(st, {m, kind, key} = what, from, to) do
    start = max(from, div(to - 1, @day) * @day)

    case pages(st, m, kind, {start, to}, :backfill, fn st, _ -> st end) do
      {:ok, st} ->
        cursor = put_in(st.cursor, ["backfill", "days", key], start)
        Integrations.save_cursor(st.inst.id, cursor)
        backfill_days(%{st | cursor: cursor}, what, from, start)

      {:error, msg, st} ->
        failed(st, m, kind, msg)
    end
  end

  defp time(s) when is_binary(s) do
    with {:ok, dt, _} <- DateTime.from_iso8601(s), do: {:ok, DateTime.to_unix(dt, :millisecond)}
  end

  defp time(_), do: :error

  # --- pages --------------------------------------------------------------------------------------------------------

  # every page of `[from, to)`; `saved.(state, last_ms)` after each
  defp pages(st, m, kind, range, mode, saved, cursor \\ nil)

  defp pages(st, m, kind, {from, to} = range, mode, saved, cursor) do
    body = %{
      env_id: m.remote,
      kind: kind,
      from: from,
      to: to,
      cursor: cursor,
      limit: Instance.setting(:peering_sync_page),
      max_bytes: div(elem(Client.max_answer(), 0) * 3, 4)
    }

    with {:ok, %{"rows" => rows} = page} when is_list(rows) <- export(st.inst, body),
         {:ok, rows} <- normal(kind, rows),
         {:ok, stats} <- write(st.inst, m, kind, rows, mode) do
      st = %{
        st
        | stats: Map.merge(st.stats, Map.take(stats, Map.keys(@zero)), fn _, a, b -> a + b end)
      }

      case page["next"] do
        next when is_binary(next) and next != cursor ->
          pages(saved.(st, position(next) || from), m, kind, range, mode, saved, next)

        _ ->
          {:ok, st}
      end
    else
      {:ok, _} -> {:error, "the peer's answer was not a page of rows", st}
      {:error, %Error{message: msg}} -> {:error, msg, st}
      {:error, msg} -> {:error, msg, st}
    end
  end

  # `<ms>:<key>` (`Ket.Ops.Peering.Export`)
  defp position(cursor) do
    case Integer.parse(cursor) do
      {ms, ":" <> _} -> ms
      _ -> nil
    end
  end

  defp export(inst, body, tries \\ @tries) do
    case Remote.post(inst, "export", Map.reject(body, fn {_, v} -> v == nil end)) do
      {:error, %Error{code: :rate_limited, details: %{retry_after: s}}} when tries > 1 ->
        Process.sleep(min(s, 60) * 1000)
        export(inst, body, tries - 1)

      other ->
        other
    end
  end

  defp normal(kind, rows) do
    Enum.reduce_while(rows, {:ok, []}, fn row, {:ok, acc} ->
      case is_map(row) && Rows.normalize(kind, row) do
        {:ok, row} ->
          {:cont, {:ok, [row | acc]}}

        _ ->
          {:halt,
           {:error, "the peer sends #{kind} in a format this Ket does not read: upgrade this one"}}
      end
    end)
    |> case do
      {:ok, rows} -> {:ok, Enum.reverse(rows)}
      error -> error
    end
  end

  # --- writing ------------------------------------------------------------------------------------------------------

  defp write(_inst, _m, _kind, [], _mode), do: {:ok, %{}}

  defp write(inst, m, "events", rows, mode) do
    rows =
      Enum.filter(rows, &(match?({:ok, _}, Ecto.UUID.cast(&1["uuid"])) and is_integer(&1["ts"])))

    events = for r <- Enum.uniq_by(rows, & &1["uuid"]), do: {r["uuid"], Portable.from_row(r)}
    import_new(inst, m, events, mode)
  end

  # shortcut: one `$set` per user, properties and day, so A → B → A within a day keeps B until the next; carry the
  # properties' version in the row if that matters
  defp write(inst, m, "users", rows, _mode) do
    events =
      for %{"app_user_id" => id, "properties" => props, "last_seen" => ts} <- rows,
          is_binary(id) and id != "" and is_map(props) and props != %{} and is_integer(ts) do
        sid = Jason.encode!([id, div(ts, @day), Enum.sort(props) |> Enum.map(&Tuple.to_list/1)])
        uuid = Imports.uuid(inst.id, sid)
        {uuid, %{"event" => "$set", "ts" => ts, "app_user_id" => id, "set" => props}}
      end

    import_new(inst, m, events, :backfill)
  end

  defp write(inst, m, kind, rows, _mode) do
    items = for r <- rows, do: Item.new({@otel[kind], columns(r)}, false)

    token =
      "peer:" <>
        (:sha256
         |> :crypto.hash(:erlang.term_to_binary({inst.id, m.env.id, rows}))
         |> Base.encode16())

    Import.write(inst, m.env.id, kind, Item.request(kind, items), token,
      source: "peer:" <> inst.name
    )
  end

  # columns of `Ket.Analytics.Schema`, all of them atoms of `Ket.Ingest.Rows`
  defp columns(row), do: Map.new(row, fn {k, v} -> {String.to_existing_atom(k), v} end)

  # a uuid the environment already has, from whatever source, is not written again: the per-user and per-session
  # aggregates would count it twice
  defp import_new(_inst, _m, [], _mode), do: {:ok, %{}}

  defp import_new(inst, m, events, mode) do
    with {:ok, stored} <- stored(m.env.id, events),
         fresh = Enum.reject(events, fn {uuid, _} -> uuid in stored end),
         {:ok, stats} <- Imports.write(%{inst | env_id: m.env.id}, fresh, mode) do
      gone = length(events) - length(fresh)
      {:ok, %{stats | "read" => length(events), "deduped" => stats["deduped"] + gone}}
    end
  end

  defp stored(env_id, events) do
    {:ok, env} = Ket.ID.decode(env_id, "env")
    {from, to} = events |> Enum.map(fn {_, e} -> e["ts"] end) |> Enum.min_max()

    sql = """
    SELECT DISTINCT toString(uuid) FROM #{Analytics.database()}.events
    WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC')
      AND ts <= fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND uuid IN {ids:Array(UUID)}
    """

    # a user's `$set` keeps its uuid for the day, its time moves with the user
    params = %{
      "env" => Ecto.UUID.load!(env),
      "from" => from - @day,
      "to" => to + @day,
      "ids" => Enum.map(events, &elem(&1, 0))
    }

    case Analytics.query({sql, params}, conn: :read) do
      {:ok, %{rows: rows}} -> {:ok, MapSet.new(rows, &hd/1)}
      {:error, e} -> {:error, Error.ch_unavailable(__MODULE__, e).message}
    end
  end

  defp now, do: System.os_time(:millisecond)
end
