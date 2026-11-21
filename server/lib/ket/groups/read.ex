defmodule Ket.Groups.Read do
  @moduledoc """
  Group reads on ClickHouse (02 §7.3): the paged group list, a group's users, a user's groups and a type's
  property definitions. Every statement is scoped to one env (`{env:UUID}`); group keys, property names and
  values are bound params, only the registry's type index reaches SQL text.

    * `list/4` reads `group_activity` (first/last seen, events, pre-merge users of human events), newest
      `last_seen` first, with each group's current properties. `properties` filters are group-property filters
      (`Ket.Query.Filter`, scope `group`), `search` a case-insensitive substring of the key.
    * `users/5` and `of_user/4` read `events`: canonical users (merged identities count once) and their last
      event in the group; a user's groups by the `group_<i>` columns of their events.
    * `property_definitions/4`: the keys set on groups of the type, with the latest value type and how many
      groups have the key.
  """
  alias Ket.Error
  alias Ket.Query.{Ctx, Filter, Limits, Params, Validate}

  @max_page 1000
  @zero "00000000-0000-0000-0000-000000000000"

  @doc """
  One page of the type's groups by `last_seen` (newest first). `opts`: `:properties` (filters
  `%{prop, op, value}`), `:search`, `:limit` (1..1000, default 100), `:after` (`next` of the previous page),
  `:conn`, `:database`, `:canon_fn`.
  """
  def list(env_id, project_id, type, opts) do
    limit = page(opts[:limit])

    with {:ok, i} <- Ket.Groups.fetch_index(project_id, type),
         {:ok, ctx} <- ctx(env_id, %{type => i}, opts),
         {:ok, filters} <- filters(opts[:properties] || [], type, ctx),
         {:ok, cursor} <- cursor(opts[:after]),
         {sql, params} = list_sql(ctx, i, filters, cursor, opts[:search], limit),
         {:ok, rows} <- query(ctx, opts, sql, params),
         {:ok, props} <- props_of(ctx, i, Enum.map(rows, &hd/1), opts) do
      groups =
        for [k, fs, ls, n, users] <- rows,
            do: %{
              group_type: type,
              group_key: k,
              first_seen: fs,
              last_seen: ls,
              event_count: n,
              users: users,
              properties: Map.get(props, k, %{})
            }

      {:ok, %{groups: groups, next: if(length(rows) == limit, do: encode(List.last(rows)))}}
    end
  end

  defp list_sql(ctx, i, filters, cursor, search, limit) do
    col = "group_#{i}"
    params = Params.new(ctx.env_id, "UTC", ctx.now)
    {preds, params} = Enum.map_reduce(filters, params, &Filter.sql(&1, ctx, &2))
    {search, params} = search(search, params)
    {after_preds, params} = after_preds(cursor, col, params)

    sql = """
    SELECT #{col}, fs, ls, n, users FROM (
      SELECT group_key AS #{col}, min(first_seen) AS fs, max(last_seen) AS ls, sum(event_count) AS n,
             uniqMerge(users) AS users
      FROM #{ctx.database}.group_activity
      WHERE env_id = {env:UUID} AND group_type_index = #{i}#{search}
      GROUP BY group_key
    )
    WHERE 1#{Enum.map_join(preds ++ after_preds, "", &" AND #{&1}")}
    ORDER BY ls DESC, #{col} LIMIT #{limit}
    """

    {sql, params.map}
  end

  @doc """
  One page of the canonical users with events in the group, in user id order: `%{users: [%{user_id, last_seen,
  event_count}], next}`. `opts`: `:limit`, `:after` (a `usr_` id), `:conn`, `:database`, `:canon_fn`.
  """
  def users(env_id, project_id, type, key, opts) do
    limit = page(opts[:limit])

    with {:ok, i} <- Ket.Groups.fetch_index(project_id, type),
         {:ok, ctx} <- ctx(env_id, %{}, opts),
         {:ok, after_u} <- user_uuid(opts[:after], @zero),
         params = %{"env" => ctx.env_id, "k" => key, "after" => after_u},
         {:ok, rows} <- query(ctx, opts, users_sql(ctx, i, limit), params) do
      users = for [u, ls, n] <- rows, do: %{user_id: usr(u), last_seen: ls, event_count: n}
      {:ok, %{users: users, next: if(length(users) == limit, do: List.last(users).user_id)}}
    end
  end

  # shortcut: group columns have no index, so this reads the env's events; add a skip index if it is slow
  defp users_sql(ctx, i, limit) do
    """
    SELECT toString(u), max(ts), count()
    FROM (SELECT #{ctx.canon_fn}(user_id) AS u, ts FROM #{ctx.database}.events
          WHERE env_id = {env:UUID} AND group_#{i} = {k:String} AND is_bot = 0)
    GROUP BY u HAVING u > {after:UUID} ORDER BY u LIMIT #{limit}
    """
  end

  @doc """
  The groups of a user (`usr_` id; merged identities included), latest activity first: `%{groups:
  [%{group_type, group_key, last_seen, event_count}]}` (at most 1000). `opts`: `:conn`, `:database`, `:canon_fn`.
  """
  def of_user(env_id, project_id, user_id, opts) do
    with {:ok, ctx} <- ctx(env_id, %{}, opts),
         {:ok, u} <- user_uuid(user_id, nil) do
      names = Map.new(Ket.Groups.type_indexes(project_id), fn {n, i} -> {i, n} end)
      cols = Enum.map_join(0..4, ", ", &"(toUInt8(#{&1}), group_#{&1})")

      # shortcut: `ket_canon(user_id) = ...` reads the env's events; pass the merged ids to use idx_user if slow
      sql = """
      SELECT g.1 AS t, g.2 AS k, max(ts) AS ls, count()
      FROM #{ctx.database}.events
      ARRAY JOIN arrayFilter(x -> x.2 != '', [#{cols}]) AS g
      WHERE env_id = {env:UUID} AND #{ctx.canon_fn}(user_id) = #{ctx.canon_fn}({u:UUID}) AND is_bot = 0
      GROUP BY t, k ORDER BY ls DESC, t, k LIMIT #{@max_page}
      """

      with {:ok, rows} <- query(ctx, opts, sql, %{"env" => ctx.env_id, "u" => u}) do
        {:ok,
         %{
           groups:
             for(
               [t, k, ls, n] <- rows,
               Map.has_key?(names, t),
               do: %{group_type: names[t], group_key: k, last_seen: ls, event_count: n}
             )
         }}
      end
    end
  end

  @doc """
  The property keys of the type's groups: `[%{key, type, groups}]` by key (at most 1000), `type` the latest
  value type, `groups` the groups whose current value is set. `opts`: `:conn`, `:database`.
  """
  def property_definitions(env_id, project_id, type, opts) do
    with {:ok, i} <- Ket.Groups.fetch_index(project_id, type),
         {:ok, ctx} <- ctx(env_id, %{}, opts) do
      sql = """
      SELECT key, toString(argMax(vt, ver)), count()
      FROM (
        SELECT group_key, key, argMax(value_type, version) AS vt, max(version) AS ver,
               argMax(is_deleted, version) AS del
        FROM #{ctx.database}.group_properties
        WHERE env_id = {env:UUID} AND group_type_index = #{i}
        GROUP BY group_key, key HAVING del = 0 AND vt != 'null'
      )
      GROUP BY key ORDER BY key LIMIT #{@max_page}
      """

      with {:ok, rows} <- query(ctx, opts, sql, %{"env" => ctx.env_id}) do
        {:ok, for([k, t, n] <- rows, do: %{key: k, type: t, groups: n})}
      end
    end
  end

  # ---- helpers ----

  defp ctx(env_id, types, opts) do
    Ctx.new(
      env_id: env_id,
      database: Keyword.get(opts, :database, "ket"),
      canon_fn: Keyword.get(opts, :canon_fn, "ket_canon"),
      group_types: types,
      op: Keyword.get(opts, :op, "groups.read")
    )
  end

  defp filters(props, type, ctx) do
    props
    |> Enum.map(&%{scope: "group", group_type: type, prop: &1.prop, op: &1.op, value: &1[:value]})
    |> Validate.filters(ctx.limits)
  end

  defp search(nil, params), do: {"", params}

  defp search(s, params) do
    {p, params} = Params.bind(params, s, "String")
    {" AND positionCaseInsensitiveUTF8(group_key, #{p}) > 0", params}
  end

  defp after_preds(nil, _col, params), do: {[], params}

  defp after_preds({ms, key}, col, params) do
    {c, params} = Params.bind(params, ms, "Int64")
    {k, params} = Params.bind(params, key, "String")
    t = "toUnixTimestamp64Milli(ls)"
    {["(#{t} < #{c} OR (#{t} = #{c} AND #{col} > #{k}))"], params}
  end

  defp encode([k, _, ls | _]),
    do: Base.url_encode64("#{DateTime.to_unix(ls, :millisecond)}:#{k}", padding: false)

  defp cursor(nil), do: {:ok, nil}

  defp cursor(s) do
    with {:ok, text} <- Base.url_decode64(s, padding: false),
         [ms, key] <- String.split(text, ":", parts: 2),
         {n, ""} <- Integer.parse(ms) do
      {:ok, {n, key}}
    else
      _ -> {:error, Error.new(:invalid_input, "after must be the next of a previous page")}
    end
  end

  defp page(nil), do: 100
  defp page(n), do: n |> min(@max_page) |> max(1)

  defp props_of(_ctx, _i, [], _opts), do: {:ok, %{}}

  defp props_of(ctx, i, keys, opts) do
    sql = """
    SELECT group_key, key, argMax(value, version)
    FROM #{ctx.database}.group_properties
    WHERE env_id = {env:UUID} AND group_type_index = #{i} AND group_key IN {keys:Array(String)}
    GROUP BY group_key, key HAVING argMax(is_deleted, version) = 0
    """

    with {:ok, rows} <- query(ctx, opts, sql, %{"env" => ctx.env_id, "keys" => keys}) do
      {:ok,
       rows
       |> Enum.group_by(&hd/1, fn [_, k, v] -> {k, json_value(v)} end)
       |> Map.new(fn {g, kvs} -> {g, Map.new(kvs)} end)}
    end
  end

  defp query(ctx, opts, sql, params) do
    comment = Jason.encode!(%{env_id: ctx.env_id, op: ctx.op})
    settings = Limits.settings(ctx.limits, comment)

    case Ch.query(Keyword.get(opts, :conn, Ket.CH.Read), sql, params, settings: settings) do
      {:ok, %{rows: rows}} -> {:ok, rows}
      {:error, _} -> {:error, Error.new(:unavailable, "analytics store unavailable")}
    end
  end

  defp user_uuid(nil, default) when is_binary(default), do: {:ok, default}

  defp user_uuid(id, _) when is_binary(id) do
    with {:ok, bin} <- Ket.ID.decode(id, "usr"), {:ok, u} <- Ecto.UUID.load(bin) do
      {:ok, u}
    else
      _ -> {:error, Error.new(:invalid_input, "invalid user id")}
    end
  end

  defp user_uuid(_, _), do: {:error, Error.new(:invalid_input, "invalid user id")}

  defp usr(uuid), do: Ket.ID.encode("usr", Ecto.UUID.dump!(uuid))

  defp json_value(v) do
    case Jason.decode(v) do
      {:ok, term} -> term
      {:error, _} -> v
    end
  end
end
