defmodule Ket.Users.Read do
  @moduledoc """
  End-user reads on ClickHouse (02 §9, §15): the users list, a profile, its devices and event counts, and the raw
  event rows behind a user's timeline and the dashboard's event explorer. Every statement is scoped to one env
  (`{env:UUID}`); ids, names and values are bound params, only validated filters (`Ket.Query.Filter`) reach SQL.
  Users are canonical (merged identities count once, `ket_canon`), newest activity first.

    * `list/2` reads the `users` aggregate (first/last seen, events, latest app user id, and the latest non-empty
      country, OS and app version) with each user's current properties and `os` list (`user_platforms` through
      `Ket.Query.Platforms`: one entry per OS name, latest use first); `filters` are `user` and `cohort` scope
      filters (`$os_name` / `$os_type` match any of the user's platforms), `search` matches the app user id
      (substring), an exact anonymous / app user id or `usr_` id, and the `email` / `name` properties.
    * `get/3`: the same aggregate for one user plus properties, the merged ids and the distinct ids seen.
    * `devices/3`, `event_counts/3`: `user_devices` and `user_event_counts`.
    * `events/2`: `events` rows, newest first, optionally of one user (`users.timeline`), by event names, any
      insight filters and a time range (`events.list`).

  `opts[:mask]` (a `MapSet` of PII-tagged keys, OD-26; nil with pii:read) replaces those property values with
  `"[pii]"`, refuses `user` / `event` filters on those keys and leaves them out of `search` (a match would reveal the
  value). Identifiers (`app_user_id`, `distinct_id`) are not tagged properties and stay readable: tag-based masking
  cannot reach them, and the dashboard needs them to tell users apart.
  """
  alias Ket.Error
  alias Ket.Query.{Ctx, Filter, Limits, Params, Platforms, Validate}

  @max_page 1000
  @max_ids 100
  @search_props ["email", "name", "$email", "$name"]

  # ---- users list ----

  @doc """
  One page of canonical users by last seen. `opts`: `:filters` (checked by `Ket.Query.Validate`; scopes `user`,
  `cohort`), `:search`, `:limit` (1..1000, default 100), `:after` (`next`), `:mask`, `:conn`, `:database`,
  `:canon_fn`.
  """
  def list(env_id, opts) do
    limit = page(opts[:limit], 100)

    with {:ok, ctx} <- ctx(env_id, opts),
         {:ok, filters} <- user_filters(opts[:filters] || [], ctx),
         :ok <- pii_filters(filters, opts[:mask]),
         {:ok, cursor} <- cursor(opts[:after]),
         {:ok, search} <- search(env_id, opts[:search], opts[:mask]),
         {sql, params} = list_sql(ctx, filters, search, cursor, limit),
         {:ok, rows} <- query(ctx, opts, sql, params),
         {:ok, props} <- props_of(ctx, opts, Enum.map(rows, &hd/1)),
         {:ok, platforms} <- platforms_of(ctx, opts, Enum.map(rows, &hd/1)) do
      users =
        for [u | _] = row <- rows do
          row
          |> summary()
          |> Map.merge(%{
            properties: mask(Map.get(props, u, %{}), opts[:mask]),
            os: Map.get(platforms, u, [])
          })
        end

      {:ok, %{users: users, next: if(length(rows) == limit, do: encode(List.last(rows)))}}
    end
  end

  defp user_filters(filters, ctx) do
    with {:ok, fs} <- Validate.filters(filters, ctx.limits) do
      if Enum.all?(fs, &(&1.scope in ["user", "cohort"])),
        do: {:ok, fs},
        else: {:error, Error.new(:invalid_input, "user filters take scope user or cohort")}
    end
  end

  defp pii_filters(_filters, nil), do: :ok

  defp pii_filters(filters, mask) do
    case Enum.find(filters, &(&1.scope in ["user", "event"] and MapSet.member?(mask, &1.prop))) do
      nil ->
        :ok

      f ->
        {:error,
         Error.new(:forbidden, "filtering on the PII-tagged property #{f.prop} needs pii:read")}
    end
  end

  @agg """
  min(first_seen) AS fs, max(last_seen) AS ls, sum(event_count) AS n, argMaxIfMerge(app_user_id) AS app,
  argMaxMerge(last_country) AS country, argMaxMerge(last_os) AS os, argMaxMerge(last_app_version) AS ver
  """

  defp list_sql(ctx, filters, search, cursor, limit) do
    params = Params.new(ctx.env_id, "UTC", ctx.now)
    {preds, params} = Enum.map_reduce(filters, params, &Filter.sql(&1, ctx, &2))
    {outer, params} = search_preds(search, ctx, params)
    {after_preds, params} = after_preds(cursor, params)

    sql = """
    SELECT toString(u), fs, ls, n, app, country, os, ver FROM (
      SELECT #{ctx.canon_fn}(user_id) AS u, #{@agg}
      FROM #{ctx.database}.users
      WHERE env_id = {env:UUID}#{Enum.map_join(preds, "", &" AND #{&1}")}
      GROUP BY u
    )
    WHERE 1#{Enum.map_join(outer ++ after_preds, "", &" AND #{&1}")}
    ORDER BY ls DESC, u LIMIT #{limit}
    """

    {sql, params.map}
  end

  defp search(_env_id, nil, _mask), do: {:ok, nil}

  defp search(_env_id, "usr_" <> _ = s, _mask) do
    with {:ok, u} <- user_uuid(s), do: {:ok, {:user, u}}
  end

  defp search(env_id, s, mask) do
    derived =
      for kind <- [:anonymous, :app_user],
          do: env_id |> Ket.ID.derive_user(kind, s) |> user_uuid() |> elem(1)

    # PII-tagged keys are not searchable without pii:read (the match would reveal the value)
    keys = Enum.reject(@search_props, &(mask && MapSet.member?(mask, &1)))
    {:ok, {:text, s, derived, keys}}
  end

  defp search_preds(nil, _ctx, params), do: {[], params}

  defp search_preds({:user, u}, ctx, params) do
    {p, params} = Params.bind(params, u, "UUID")
    {["u = #{ctx.canon_fn}(#{p})"], params}
  end

  defp search_preds({:text, s, derived, keys}, ctx, params) do
    {p, params} = Params.bind(params, s, "String")
    {ids, params} = Params.bind(params, derived, "Array(String)")
    {ks, params} = Params.bind(params, keys, "Array(String)")

    props =
      "SELECT #{ctx.canon_fn}(user_id) FROM #{ctx.database}.user_properties " <>
        "WHERE env_id = {env:UUID} AND has(#{ks}, key) AND is_deleted = 0 " <>
        "AND positionCaseInsensitiveUTF8(JSONExtractString(value), #{p}) > 0"

    # the derived ids are canonicalized in a subquery, not a lambda (DuckDB's ket_canon reads a table, which a
    # lambda may not)
    {[
       "(positionCaseInsensitiveUTF8(app, #{p}) > 0 OR " <>
         "u IN (SELECT #{ctx.canon_fn}(toUUID(x)) FROM (SELECT arrayJoin(#{ids}) AS x)) OR u IN (#{props}))"
     ], params}
  end

  defp after_preds(nil, params), do: {[], params}

  defp after_preds({ms, u}, params) do
    {c, params} = Params.bind(params, ms, "Int64")
    {k, params} = Params.bind(params, u, "UUID")
    t = "toUnixTimestamp64Milli(ls)"
    {["(#{t} < #{c} OR (#{t} = #{c} AND u > #{k}))"], params}
  end

  defp summary([u, fs, ls, n, app, country, os, ver]) do
    %{
      user_id: usr(u),
      app_user_id: blank(app),
      first_seen: fs,
      last_seen: ls,
      event_count: n,
      country: blank(country),
      last_os: blank(os),
      app_version: blank(ver)
    }
  end

  # ---- one user ----

  @doc """
  The profile of `user_id` (a `usr_` id; a merged-away id resolves to its canonical user): the `list/2` fields plus
  `initial_referring_domain`, `initial_utm_source`, `properties`, `merged_ids` (`[%{user_id, distinct_id, reason,
  merged_at}]`) and `distinct_ids` (`[%{distinct_id, first_seen, last_seen, event_count}]`, at most 100 each).
  `not_found` when the user has neither events nor properties.
  """
  def get(env_id, user_id, opts) do
    with {:ok, ctx} <- ctx(env_id, opts),
         {:ok, u} <- user_uuid(user_id),
         params = %{"env" => ctx.env_id, "u" => u},
         {:ok, [row]} <- query(ctx, opts, profile_sql(ctx), params),
         [canon | _] = row,
         {:ok, props} <- props_of(ctx, opts, [canon]),
         {:ok, merged} <- query(ctx, opts, merged_sql(ctx), params),
         {:ok, ids} <- user_ids(ctx, opts, u),
         {:ok, distinct} <- query(ctx, opts, distinct_sql(ctx), Map.put(params, "ids", ids)),
         {:ok, platforms} <- platforms_of(ctx, opts, [canon]) do
      props = Map.get(props, canon, %{})

      if List.last(row) == 0 and props == %{} and merged == [] do
        {:error, Error.new(:not_found, "user not found", %{field: "user"})}
      else
        {:ok,
         row
         |> profile(props, merged, distinct, opts[:mask])
         |> Map.put(:os, Map.get(platforms, canon, []))}
      end
    end
  end

  defp profile_sql(ctx) do
    """
    SELECT toString(#{ctx.canon_fn}({u:UUID})), #{@agg},
           argMinMerge(initial_referring_domain), argMinMerge(initial_utm_source), count()
    FROM #{ctx.database}.users
    WHERE env_id = {env:UUID} AND #{ctx.canon_fn}(user_id) = #{ctx.canon_fn}({u:UUID})
    """
  end

  defp merged_sql(ctx) do
    """
    SELECT toString(from_user_id), argMax(from_distinct_id, version), toString(argMax(reason, version)),
           max(created_at)
    FROM #{ctx.database}.user_id_overrides
    WHERE env_id = {env:UUID}
    GROUP BY from_user_id
    HAVING argMax(is_deleted, version) = 0 AND from_user_id != #{ctx.canon_fn}({u:UUID})
       AND #{ctx.canon_fn}(from_user_id) = #{ctx.canon_fn}({u:UUID})
    ORDER BY max(created_at) DESC LIMIT #{@max_ids}
    """
  end

  # the raw ids of `u`'s canonical user (itself and every id merged into it): `user_id IN` uses idx_user, where
  # `ket_canon(user_id) = ...` would read every granule of the env's events
  # shortcut: at most 10,000 merged ids per user; raise it if one canonical user ever absorbs more
  defp user_ids(ctx, opts, u) do
    sql = """
    SELECT groupUniqArray(10000)(toString(id)) FROM (
      SELECT #{ctx.canon_fn}({u:UUID}) AS id
      UNION ALL
      SELECT from_user_id AS id FROM #{ctx.database}.user_id_overrides
      WHERE env_id = {env:UUID}
      GROUP BY from_user_id
      HAVING argMax(is_deleted, version) = 0 AND #{ctx.canon_fn}(from_user_id) = #{ctx.canon_fn}({u:UUID})
    )
    """

    with {:ok, [[ids]]} <- query(ctx, opts, sql, %{"env" => ctx.env_id, "u" => u}), do: {:ok, ids}
  end

  defp distinct_sql(ctx) do
    """
    SELECT distinct_id, min(ts), max(ts), count()
    FROM #{ctx.database}.events
    WHERE env_id = {env:UUID} AND user_id IN {ids:Array(UUID)} AND distinct_id != ''
    GROUP BY distinct_id ORDER BY max(ts) DESC LIMIT #{@max_ids}
    """
  end

  defp profile(row, props, merged, distinct, mask) do
    [u, fs, ls, n, app, country, os, ver, ref, utm, rows] = row
    seen? = rows > 0 and n > 0

    %{
      user_id: usr(u),
      app_user_id: blank(app),
      first_seen: if(seen?, do: fs),
      last_seen: if(seen?, do: ls),
      event_count: if(seen?, do: n, else: 0),
      country: blank(country),
      last_os: blank(os),
      app_version: blank(ver),
      initial_referring_domain: blank(ref),
      initial_utm_source: blank(utm),
      properties: mask(props, mask),
      merged_ids:
        for(
          [id, d, reason, at] <- merged,
          do: %{user_id: usr(id), distinct_id: blank(d), reason: reason, merged_at: at}
        ),
      distinct_ids:
        for(
          [d, f, l, c] <- distinct,
          do: %{distinct_id: d, first_seen: f, last_seen: l, event_count: c}
        )
    }
  end

  @doc "A user's devices, latest first (at most 100): `%{devices: [%{device_id, first_seen, last_seen, ...}]}`."
  def devices(env_id, user_id, opts) do
    with {:ok, ctx} <- ctx(env_id, opts), {:ok, u} <- user_uuid(user_id) do
      sql = """
      SELECT toString(device_id), min(first_seen), max(last_seen) AS ls, sum(event_count), argMaxMerge(os),
             argMaxMerge(os_version), argMaxMerge(browser), argMaxMerge(device_type), argMaxMerge(device_model),
             argMaxMerge(app_version)
      FROM #{ctx.database}.user_devices
      WHERE env_id = {env:UUID} AND #{ctx.canon_fn}(user_id) = #{ctx.canon_fn}({u:UUID})
      GROUP BY device_id ORDER BY ls DESC LIMIT #{@max_ids}
      """

      with {:ok, rows} <- query(ctx, opts, sql, %{"env" => ctx.env_id, "u" => u}) do
        {:ok,
         %{
           devices:
             for [id, fs, ls, n, os, osv, br, dt, dm, av] <- rows do
               %{
                 device_id: id,
                 first_seen: fs,
                 last_seen: ls,
                 event_count: n,
                 os: blank(os),
                 os_version: blank(osv),
                 browser: blank(br),
                 device_type: blank(dt),
                 device_model: blank(dm),
                 app_version: blank(av)
               }
             end
         }}
      end
    end
  end

  @doc """
  A user's event counts over the last `opts[:days]` days (default 90): `%{events: [%{event, count, last_day}]}` by
  count (at most 1000) and `daily: [%{day, count}]` (all events per day, oldest first).
  """
  def event_counts(env_id, user_id, opts) do
    days = opts[:days] || 90

    with {:ok, ctx} <- ctx(env_id, opts), {:ok, u} <- user_uuid(user_id) do
      base = """
      FROM #{ctx.database}.user_event_counts
      WHERE env_id = {env:UUID} AND #{ctx.canon_fn}(user_id) = #{ctx.canon_fn}({u:UUID})
        AND day > today() - #{days}
      """

      params = %{"env" => ctx.env_id, "u" => u}

      with {:ok, events} <-
             query(
               ctx,
               opts,
               "SELECT event, sum(count) AS c, max(day) #{base} GROUP BY event ORDER BY c DESC, event LIMIT #{@max_page}",
               params
             ),
           {:ok, daily} <-
             query(ctx, opts, "SELECT day, sum(count) #{base} GROUP BY day ORDER BY day", params) do
        {:ok,
         %{
           events: for([e, c, d] <- events, do: %{event: e, count: c, last_day: d}),
           daily: for([d, c] <- daily, do: %{day: d, count: c})
         }}
      end
    end
  end

  # ---- events ----

  @doc """
  One page of `events` rows, newest first. `opts`: `:user_id` (a `usr_` id: that canonical user's events),
  `:uuid` (one event), `:session_id` (one session's events), `:events` (names), `:filters` (insight filters, checked here; `:group_types` for group scope), `:since` /
  `:until` (`DateTime`; without a user, `since` defaults to 30 days ago), `:include_bots` (default false), `:limit` (1..1000, default
  100), `:after` (`next`), `:mask`, `:conn`, `:database`, `:canon_fn`.
  """
  def events(env_id, opts) do
    limit = page(opts[:limit], 100)

    with {:ok, ctx} <- ctx(env_id, opts),
         {:ok, filters} <- Validate.filters(opts[:filters] || [], ctx.limits),
         :ok <- pii_filters(filters, opts[:mask]),
         {:ok, user} <- optional_user(opts[:user_id]),
         {:ok, user} <- user_ids_of(ctx, opts, user),
         {:ok, cursor} <- cursor(opts[:after]),
         {sql, params} = events_sql(ctx, opts, filters, user, cursor, limit),
         {:ok, rows} <- query(ctx, opts, sql, params) do
      events = Enum.map(rows, &event_row(&1, opts[:mask]))
      {:ok, %{events: events, next: if(length(rows) == limit, do: encode_event(List.last(rows)))}}
    end
  end

  defp events_sql(ctx, opts, filters, user, cursor, limit) do
    params = Params.new(ctx.env_id, "UTC", ctx.now)
    {preds, params} = Enum.map_reduce(filters, params, &Filter.sql(&1, ctx, &2))

    # a user's timeline, one event or one session read all retention; the explorer defaults to the last 30 days
    one? = opts[:uuid] != nil or opts[:session_id] != nil
    since = opts[:since] || if(is_nil(user) and not one?, do: DateTime.add(ctx.now, -30, :day))
    names = if opts[:events] in [nil, []], do: nil, else: opts[:events]
    canon = ctx.canon_fn

    {extra, params} =
      Enum.flat_map_reduce(
        [
          since: since,
          until: opts[:until],
          events: names,
          user: user,
          uuid: opts[:uuid],
          session: opts[:session_id],
          cursor: cursor
        ],
        params,
        fn
          {_, nil}, params -> {[], params}
          pred, params -> event_pred(pred, canon, params)
        end
      )

    bots = if opts[:include_bots], do: [], else: ["is_bot = 0"]

    sql = """
    SELECT toString(uuid), event, ts, distinct_id, toString(#{canon}(user_id)), toString(session_id),
           toJSONString(properties), os, browser, device_type, country_code, city, pathname, url, screen_name,
           app_version, lib, is_bot, os_version, browser_version, device_model
    FROM #{ctx.database}.events
    WHERE env_id = {env:UUID}#{Enum.map_join(extra ++ bots ++ preds, "", &" AND #{&1}")}
    ORDER BY ts DESC, uuid DESC LIMIT #{limit}
    """

    {sql, params.map}
  end

  defp event_pred({:since, dt}, _canon, params) do
    {p, params} = Params.bind(params, DateTime.to_unix(dt, :millisecond), "Int64")
    {["ts >= fromUnixTimestamp64Milli(#{p})"], params}
  end

  defp event_pred({:until, dt}, _canon, params) do
    {p, params} = Params.bind(params, DateTime.to_unix(dt, :millisecond), "Int64")
    {["ts < fromUnixTimestamp64Milli(#{p})"], params}
  end

  defp event_pred({:events, names}, _canon, params) do
    {p, params} = Params.bind(params, names, "Array(String)")
    {["has(#{p}, event)"], params}
  end

  defp event_pred({:uuid, id}, _canon, params) do
    {p, params} = Params.bind(params, id, "UUID")
    {["uuid = #{p}"], params}
  end

  defp event_pred({:session, id}, _canon, params) do
    {p, params} = Params.bind(params, id, "UUID")
    {["session_id = #{p}"], params}
  end

  defp event_pred({:user, ids}, _canon, params) do
    {p, params} = Params.bind(params, ids, "Array(UUID)")
    {["user_id IN #{p}"], params}
  end

  defp event_pred({:cursor, {ms, id}}, _canon, params) do
    {c, params} = Params.bind(params, ms, "Int64")
    {k, params} = Params.bind(params, id, "UUID")
    t = "toUnixTimestamp64Milli(ts)"
    {["(#{t} < #{c} OR (#{t} = #{c} AND uuid < #{k}))"], params}
  end

  @zero "00000000-0000-0000-0000-000000000000"

  defp event_row(row, mask) do
    [
      uuid,
      event,
      ts,
      distinct,
      u,
      session,
      props,
      os,
      br,
      dt,
      cc,
      city,
      path,
      url,
      screen,
      av,
      lib,
      bot,
      os_v,
      br_v,
      model
    ] =
      row

    %{
      uuid: uuid,
      event: event,
      ts: ts,
      distinct_id: distinct,
      user_id: usr(u),
      session_id: if(session != @zero, do: session),
      properties:
        case Jason.decode(props) do
          {:ok, %{} = p} -> mask(p, mask)
          _ -> %{}
        end,
      os: blank(os),
      os_version: blank(os_v),
      browser: blank(br),
      browser_version: blank(br_v),
      device_type: blank(dt),
      device_model: blank(model),
      country: blank(cc),
      city: blank(city),
      pathname: blank(path),
      url: blank(url),
      screen_name: blank(screen),
      app_version: blank(av),
      lib: blank(lib),
      is_bot: bot == 1
    }
  end

  defp user_ids_of(_ctx, _opts, nil), do: {:ok, nil}
  defp user_ids_of(ctx, opts, u), do: user_ids(ctx, opts, u)

  defp optional_user(nil), do: {:ok, nil}
  defp optional_user(id), do: user_uuid(id)

  defp encode_event([uuid, _, ts | _]),
    do: Base.url_encode64("#{DateTime.to_unix(ts, :millisecond)}:#{uuid}", padding: false)

  # ---- helpers ----

  defp ctx(env_id, opts) do
    Ctx.new(
      env_id: env_id,
      database: Keyword.get(opts, :database, "ket"),
      canon_fn: opts[:canon_fn],
      group_types: opts[:group_types] || %{},
      op: Keyword.get(opts, :op, "users.read")
    )
  end

  @doc """
  The current properties of canonical users `uuids` (UUID strings), one statement: `{:ok, %{uuid => props}}`
  (users without properties are absent). `opts`: `:conn`, `:database`, `:canon_fn`. Broadcast estimates read the
  addresses and consent flags of their sample through it (#417).
  """
  @spec props(String.t(), [String.t()], keyword()) :: {:ok, map()} | {:error, Error.t()}
  def props(env_id, uuids, opts \\ []) do
    with {:ok, ctx} <- ctx(env_id, opts), do: props_of(ctx, opts, uuids)
  end

  defp props_of(_ctx, _opts, []), do: {:ok, %{}}

  defp props_of(ctx, opts, uuids) do
    sql = """
    SELECT toString(#{ctx.canon_fn}(user_id)) AS u, key, argMax(value, version)
    FROM #{ctx.database}.user_properties
    WHERE env_id = {env:UUID} AND #{ctx.canon_fn}(user_id) IN {us:Array(UUID)}
    GROUP BY u, key HAVING argMax(is_deleted, version) = 0
    """

    with {:ok, rows} <- query(ctx, opts, sql, %{"env" => ctx.env_id, "us" => uuids}) do
      {:ok,
       rows
       |> Enum.group_by(&hd/1, fn [_, k, v] -> {k, json_value(v)} end)
       |> Map.new(fn {u, kvs} -> {u, Map.new(kvs)} end)}
    end
  end

  # the `os` lists of canonical users (`Ket.Query.Platforms`), at most 20 raw platforms each
  defp platforms_of(_ctx, _opts, []), do: {:ok, %{}}

  defp platforms_of(ctx, opts, uuids) do
    sql = """
    SELECT toString(#{ctx.canon_fn}(user_id)) AS u, os, lib, min(first_seen), max(last_seen) AS ls,
           sum(event_count), argMaxMerge(os_version), argMaxMerge(device_type), argMaxMerge(device_model),
           argMaxMerge(browser), argMaxMerge(browser_version), argMaxMerge(lib_version), argMaxMerge(app_version)
    FROM #{ctx.database}.user_platforms
    WHERE env_id = {env:UUID} AND #{ctx.canon_fn}(user_id) IN {us:Array(UUID)}
    GROUP BY u, os, lib ORDER BY ls DESC LIMIT 20 BY u
    """

    with {:ok, rows} <- query(ctx, opts, sql, %{"env" => ctx.env_id, "us" => uuids}) do
      {:ok,
       rows
       |> Enum.group_by(&hd/1, &platform_row/1)
       |> Map.new(fn {u, rs} -> {u, Platforms.entries(rs)} end)}
    end
  end

  defp platform_row([_u, os, lib, fs, ls, n, osv, dt, dm, br, brv, libv, av]),
    do: %{
      os: os,
      lib: blank(lib),
      first_seen: fs,
      last_seen: ls,
      event_count: n,
      os_version: blank(osv),
      device_type: blank(dt),
      device_model: blank(dm),
      browser: blank(br),
      browser_version: blank(brv),
      lib_version: blank(libv),
      app_version: blank(av)
    }

  # OD-26: PII-tagged values masked
  defp mask(props, nil), do: props

  defp mask(props, keys),
    do: Map.new(props, fn {k, v} -> {k, if(MapSet.member?(keys, k), do: "[pii]", else: v)} end)

  defp encode([u, _, ls | _]),
    do: Base.url_encode64("#{DateTime.to_unix(ls, :millisecond)}:#{u}", padding: false)

  defp cursor(nil), do: {:ok, nil}

  defp cursor(s) do
    with {:ok, text} <- Base.url_decode64(s, padding: false),
         [ms, id] <- String.split(text, ":", parts: 2),
         {n, ""} <- Integer.parse(ms),
         {:ok, uuid} <- Ecto.UUID.cast(id) do
      {:ok, {n, uuid}}
    else
      _ -> {:error, Error.new(:invalid_input, "after must be the next of a previous page")}
    end
  end

  defp page(nil, default), do: default
  defp page(n, _default), do: n |> min(@max_page) |> max(1)

  defp query(ctx, opts, sql, params) do
    comment = Jason.encode!(%{env_id: ctx.env_id, op: ctx.op})
    settings = Limits.settings(ctx.limits, comment)

    case Ket.Analytics.query({sql, params}, conn: opts[:conn] || :read, settings: settings) do
      {:ok, %{rows: rows}} -> {:ok, rows}
      {:error, e} -> {:error, Error.ch_unavailable(__MODULE__, e)}
    end
  end

  defp user_uuid(id) when is_binary(id) do
    with {:ok, bin} <- Ket.ID.decode(id, "usr"), {:ok, u} <- Ecto.UUID.load(bin) do
      {:ok, u}
    else
      _ -> {:error, Error.new(:invalid_input, "invalid user id")}
    end
  end

  defp user_uuid(_), do: {:error, Error.new(:invalid_input, "invalid user id")}

  defp usr(uuid), do: Ket.ID.encode("usr", Ecto.UUID.dump!(uuid))

  defp blank(""), do: nil
  defp blank(v), do: v

  defp json_value(v) do
    case Jason.decode(v) do
      {:ok, term} -> term
      {:error, _} -> v
    end
  end
end
