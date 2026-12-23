defmodule Ket.Peering.Export do
  @moduledoc """
  The rows a share gives (21 §9.2), for `peering.export`: one page of a data kind in `[from, to)` ordered by
  `(time, key)`, or the row count of every hour for the reconcile. The rows are `Ket.Peering.Rows`, times as epoch
  milliseconds, 64-bit numbers and uuids as text or number.

  Left out: rows another instance gave this one (`import:ket`, `peer:*`), or two instances that read each other
  would never finish, and rows of erased subjects. Reads run as the share's database user (`Ket.Peering.Scopes`),
  except filtered `users`: their filter needs the merged row, so it is a condition of this module's own statement.

  Masking (`mask`: the PII-tagged keys, `policy`: the env's PII policy; nil with `pii: raw`): tagged properties read
  `"[pii]"` in events and are left out of users, the columns they are promoted to are empty (a tagged `$current_url`
  or `$referrer` also those read from it, as at ingest: `covered/1`), `ip` is empty, telemetry goes through `Ket.Compliance.PII.mask/3`
  and loses its identity columns.

  An event also carries its `groups` by type name (`groups`: the project's `%{name => index}`), because the number of
  a `group_<n>` column means another type in another project.
  """
  alias Ket.Analytics.Schema
  alias Ket.Compliance.{PII, Suppression}
  alias Ket.Error
  alias Ket.Ingest.{Enrich, RateLimit}
  alias Ket.Obs.TraceQL
  alias Ket.Peering.{Filters, FilterSQL, Rows, Scopes, Share}
  alias Ket.Query.Prop

  @kinds ~w(events users traces logs metrics)
  @masked "[pii]"
  # what ingest reads from a URL
  @derived %{
    "url" => ~w(host pathname utm_source utm_medium utm_campaign utm_content utm_term),
    "referrer" => ~w(referring_domain)
  }
  # user columns that hold an event column's value
  @from_events %{
    "initial_referring_domain" => "referring_domain",
    "initial_utm_source" => "utm_source",
    "last_os" => "os",
    "last_app_version" => "app_version",
    "last_country" => "country_code"
  }

  @type query :: %{
          kind: String.t(),
          from: integer(),
          to: integer(),
          cursor: {integer(), String.t()} | nil,
          limit: pos_integer(),
          max_bytes: pos_integer()
        }

  @doc "The kinds that can be synced."
  def kinds, do: @kinds

  @doc "One page: `{:ok, %{rows, next}}`; `next` is the last row's position, nil at the end. `ctx`: `mask`, `groups`."
  @spec page(map(), String.t(), query(), map()) :: {:ok, map()} | {:error, Error.t()}
  def page(share, env_id, q, ctx) do
    per_min = Share.effective_limits(share)["export_rows_per_min"]
    limit = min(q.limit, per_min)
    ctx = if ctx[:mask], do: Map.update!(ctx, :mask, &Map.merge(&1, covered(&1.keys))), else: ctx

    read = fn creds ->
      with {:ok, rows} <- rows(share, creds, env_id, %{q | limit: limit + 1}),
           :ok <- charge(share, per_min, min(length(rows), limit)),
           do: {:ok, rows}
    end

    with {:ok, rows} <- scoped(share, env_id, q.kind, read) do
      {taken, more?} = budget(Enum.take(rows, limit), q.max_bytes)
      last = List.last(taken)

      {:ok,
       %{
         rows:
           for({_, _, row} <- taken, not erased?(env_id, q.kind, row), do: wrap(q.kind, row, ctx)),
         next: if((more? or length(rows) > limit) and last, do: {elem(last, 0), elem(last, 1)})
       }}
    end
  end

  # merged users are filtered by this module, on the full table
  defp scoped(%{row_filters: %{"users" => _}} = share, env_id, "users", fun),
    do: Scopes.run(Scopes.unfiltered_users(share), env_id, fun)

  defp scoped(share, env_id, _kind, fun), do: Scopes.run(share, env_id, fun)

  defp charge(_share, _per_min, 0), do: :ok

  defp charge(share, per_min, n) do
    with {:error, secs} <-
           RateLimit.check_bucket(
             {:peer_export, share.id},
             n,
             {max(div(per_min, 60), 1), per_min}
           ),
         do:
           {:error,
            Error.new(
              :rate_limited,
              "the share gives at most #{per_min} rows a minute (its export_rows_per_min limit)",
              %{retry_after: secs}
            )}
  end

  # at least one row, however large
  defp budget(rows, max) do
    {taken, _} =
      Enum.reduce_while(rows, {[], 0}, fn {_, _, json} = row, {acc, size} ->
        size = size + byte_size(json)
        if size > max and acc != [], do: {:halt, {acc, size}}, else: {:cont, {[row | acc], size}}
      end)

    taken = Enum.reverse(taken)

    {for({ms, tie, json} <- taken, do: {ms, tie, Jason.decode!(json)}),
     length(taken) < length(rows)}
  end

  @doc "Rows per hour in `[from, to)`: `{:ok, %{hour_ms => count}}` (hours without rows are left out)."
  @spec hours(map(), String.t(), map()) :: {:ok, map()} | {:error, Error.t()}
  def hours(share, env_id, q) do
    Scopes.run(share, env_id, fn creds ->
      count_hours(creds.query, creds.database, q.kind, given(q.kind), {env_id, q.from, q.to})
    end)
  end

  @doc false
  # the same count over the rows `Ket.Peering.Sync` wrote (`cond`: a condition on them, with its params)
  def count_hours(creds, database, kind, cond, {env_id, from, to}, params \\ %{}) do
    d = Ket.Analytics.dialect()
    table = Filters.tables()[kind]

    sql = """
    SELECT #{d.to_unix_ms(hour(d))} AS h, count(DISTINCT #{tie(kind, d)}) AS n
    FROM #{database}.#{table}
    WHERE env_id = {env:UUID} AND #{window(d)} AND #{cond}
    GROUP BY h ORDER BY h
    """

    params = Map.merge(params, %{"env" => uuid(env_id), "from" => from, "to" => to})

    with {:ok, rows} <- query({sql, params}, creds),
         do: {:ok, Map.new(rows, fn [h, n] -> {int(h), int(n)} end)}
  end

  @doc """
  The newest `limit` rows of `kind` in the environment, each with whether the draft filter `src` (nil: none) lets it
  pass: `{:ok, [%{passes, row}]}`, for an admin who edits a share (`ket_shares.preview`). `ctx` as for `page/4`.
  Users take no sample: a filter means their merged row.
  """
  @spec sample(map(), String.t(), String.t(), String.t() | nil, pos_integer(), map()) ::
          {:ok, [map()]} | {:error, Error.t() | String.t()}
  def sample(creds, env_id, kind, src, limit, ctx) do
    d = Ket.Analytics.dialect()
    table = Filters.tables()[kind]
    ctx = if ctx[:mask], do: Map.update!(ctx, :mask, &Map.merge(&1, covered(&1.keys))), else: ctx

    with {:ok, cond} <- if(src, do: FilterSQL.compile(kind, src), else: {:ok, "true"}),
         sql = """
         SELECT pass_, #{d.json_row(names(table))} FROM (
           SELECT r.pass_ AS pass_, r.ms_ AS ms_, #{selects(table, d)} FROM (
             SELECT *, #{cond} AS pass_, #{d.to_unix_ms("ts")} AS ms_ FROM #{creds.database}.#{table}
             WHERE env_id = {env:UUID} AND #{given(kind)}
             ORDER BY ts DESC LIMIT {limit:UInt32}
           ) AS r
         ) AS o ORDER BY ms_ DESC
         """,
         {:ok, rows} <- query({sql, %{"env" => uuid(env_id), "limit" => limit}}, creds.query) do
      {:ok,
       for [pass, json] <- rows, row = Jason.decode!(json), not erased?(env_id, kind, row) do
         %{passes: pass in [true, 1, "1", "true"], row: mask(kind, row, ctx[:mask])}
       end}
    end
  end

  @doc "The kinds `sample/6` reads."
  def sampled, do: @kinds -- ["users"]

  # a DateTime64 again, so every dialect's `to_unix_ms` takes it
  defp hour(d), do: d.from_unix_ms("intDiv(#{d.to_unix_ms("ts")}, 3600000) * 3600000")

  defp window(d),
    do: "ts >= #{d.from_unix_ms("{from:Int64}")} AND ts < #{d.from_unix_ms("{to:Int64}")}"

  # rows of our own, not another instance's
  defp given("events"), do: "source <> 'import:ket'"
  defp given(_otel), do: "NOT startsWith(source, 'peer:')"

  # what makes a row one row, beside its time
  defp tie("events", d), do: d.str("uuid")
  defp tie("traces", _d), do: "concat(trace_id, span_id)"

  defp tie("logs", d),
    do:
      d.md5_hex(
        "concat(#{d.str("time_ns")}, '|', service_name, '|', trace_id, span_id, '|', severity_text, '|', event_name, '|', body, '|', attrs)"
      )

  defp tie("metrics", d),
    do:
      d.md5_hex(
        "concat(name, '|', #{d.str("series_hash")}, '|', service_name, '|', #{d.str(d.to_unix_ms("start_ts"))}, '|', kind)"
      )

  # --- pages --------------------------------------------------------------------------------------------------------

  defp rows(share, creds, env_id, %{kind: "users"} = q) do
    with {:ok, filter} <- users_filter(share.row_filters["users"]),
         {:ok, rows} <- query(users(creds.database, filter, env_id, q), creds.query),
         do: with_properties(rows, creds, env_id)
  end

  defp rows(_share, creds, env_id, q) do
    d = Ket.Analytics.dialect()
    table = Filters.tables()[q.kind]
    ms = d.to_unix_ms("ts")
    {seek, params} = seek(q.cursor, [ms, tie(q.kind, d)], d)

    sql = """
    SELECT ms_, tie_, #{d.json_row(names(table))} FROM (
      SELECT #{d.to_unix_ms("r.ts")} AS ms_, r.tie_ AS tie_, #{selects(table, d)} FROM (
        SELECT *, #{tie(q.kind, d)} AS tie_ FROM #{creds.database}.#{table}
        WHERE env_id = {env:UUID} AND #{window(d)} AND #{given(q.kind)}#{seek}
        ORDER BY #{ms}, tie_ LIMIT {limit:UInt32}
      ) AS r
    ) AS o ORDER BY ms_, tie_
    """

    params =
      Map.merge(params, %{
        "env" => uuid(env_id),
        "from" => max(q.from, if(q.cursor, do: elem(q.cursor, 0), else: q.from)),
        "to" => q.to,
        "limit" => q.limit
      })

    with {:ok, rows} <- query({sql, params}, creds.query),
         do: {:ok, for([ms, tie, json] <- rows, do: {int(ms), tie, json})}
  end

  defp seek(nil, _lhs, _d), do: {"", %{}}

  defp seek({ms, tie}, lhs, d),
    do:
      {" AND " <> d.tuple_gt(lhs, ["{c_ms:Int64}", "{c_tie:String}"]),
       %{"c_ms" => ms, "c_tie" => tie}}

  defp names(table), do: Schema.columns(table) -- ["env_id"]

  # times as epoch ms, the rest as stored; `r.`: an alias of a column's own name must not reach the WHERE
  defp selects(table, d) do
    for {name, type} <- Enum.zip(Schema.columns(table), Schema.types(table)), name != "env_id" do
      q = d.quote_ident(name)

      cond do
        type =~ "DateTime64" -> "#{d.to_unix_ms("r." <> q)} AS #{q}"
        type =~ "Date" -> "#{d.time_ms("r." <> q)} AS #{q}"
        type =~ ~r/\A(?:Enum|UUID|IPv)/ -> "#{d.str("r." <> q)} AS #{q}"
        true -> "r.#{q} AS #{q}"
      end
    end
    |> Enum.join(", ")
  end

  # merged rows with an app user id: an anonymous user is nobody the importing side could find again
  @users ~w(user_id first_seen last_seen event_count app_user_id last_country last_os last_app_version
    initial_referring_domain initial_utm_source)
  @merged [app_user_id: :arg_max_if] ++
            Enum.map(~w(last_country last_os last_app_version)a, &{&1, :arg_max}) ++
            [initial_referring_domain: :arg_min, initial_utm_source: :arg_min]

  defp users(database, filter, env_id, q) do
    d = Ket.Analytics.dialect()

    states =
      Enum.map_join(@merged, ", ", fn {c, how} -> "#{d.merge(how, to_string(c))} AS #{c}_" end)

    names = Enum.map_join(@merged, ", ", fn {c, _} -> "m.#{c}_ AS #{c}" end)
    rest = Enum.map_join(@users -- ~w(first_seen last_seen), ", ", &"p.#{&1} AS #{&1}")
    ms = d.to_unix_ms("last_seen")
    {seek, params} = seek(q.cursor, [ms, "user_id"], d)

    # aggregate, name, filter, convert: one level each, so no alias hides a column a condition means
    sql = """
    SELECT last_seen, user_id, #{d.json_row(@users)} FROM (
      SELECT #{rest}, #{d.to_unix_ms("p.first_seen")} AS first_seen, #{d.to_unix_ms("p.last_seen")} AS last_seen
      FROM (
        SELECT * FROM (
          SELECT m.uid AS user_id, m.fs AS first_seen, m.ls AS last_seen, m.n AS event_count, #{names}
          FROM (
            SELECT #{d.str("user_id")} AS uid, min(first_seen) AS fs, max(last_seen) AS ls, sum(event_count) AS n,
                   #{states}
            FROM #{database}.users WHERE env_id = {env:UUID} GROUP BY uid
          ) AS m
        ) AS u
        WHERE app_user_id <> '' AND #{ms} >= {from:Int64} AND #{ms} < {to:Int64} AND #{filter}#{seek}
        ORDER BY #{ms}, user_id LIMIT {limit:UInt32}
      ) AS p
    ) AS o ORDER BY last_seen, user_id
    """

    {sql,
     Map.merge(params, %{
       "env" => uuid(env_id),
       "from" => q.from,
       "to" => q.to,
       "limit" => q.limit
     })}
  end

  defp users_filter(nil), do: {:ok, "true"}

  defp users_filter(src) do
    with {:error, msg} <- FilterSQL.compile("users", src),
         do:
           {:error,
            Error.new(:forbidden, "the share's row filter of users: #{msg}", %{
              reason: "row_filter"
            })}
  end

  defp with_properties([], _creds, _env_id), do: {:ok, []}

  defp with_properties(rows, creds, env_id) do
    d = Ket.Analytics.dialect()

    sql = """
    SELECT #{d.str("user_id")} AS u, key, #{d.arg_max("value", "version", nil)}
    FROM #{creds.database}.user_properties
    WHERE env_id = {env:UUID} AND user_id IN {us:Array(UUID)}
    GROUP BY u, key HAVING #{d.arg_max("is_deleted", "version", nil)} = 0
    """

    params = %{"env" => uuid(env_id), "us" => Enum.map(rows, &Enum.at(&1, 1))}

    with {:ok, props} <- query({sql, params}, creds.query) do
      by = Enum.group_by(props, &hd/1, fn [_, k, v] -> {k, value(v)} end)

      {:ok,
       for [ms, id, json] <- rows do
         row = json |> Jason.decode!() |> Map.put("properties", Map.new(Map.get(by, id, [])))
         {int(ms), id, Jason.encode!(row)}
       end}
    end
  end

  defp value(v) do
    case Jason.decode(v) do
      {:ok, v} -> v
      _ -> v
    end
  end

  defp query({sql, params}, creds) do
    case Ket.Analytics.query({sql, params}, [conn: :read] ++ creds) do
      {:ok, %{rows: rows}} -> {:ok, rows}
      {:error, e} -> {:error, Error.ch_unavailable(__MODULE__, e)}
    end
  end

  defp uuid(env_id) do
    {:ok, bin} = Ket.ID.decode(env_id, "env")
    Ecto.UUID.load!(bin)
  end

  defp int(n) when is_integer(n), do: n
  defp int(n) when is_binary(n), do: String.to_integer(n)

  # --- what leaves --------------------------------------------------------------------------------------------------

  defp erased?(env_id, "users", r),
    do: Suppression.drop?(env_id, r["last_seen"], nil, r["app_user_id"])

  defp erased?(env_id, "events", r),
    do: Suppression.drop?(env_id, r["ts"], blank(r["anonymous_id"]), blank(r["app_user_id"]))

  defp erased?(env_id, _otel, r) do
    id = blank(r["distinct_id"])
    id != nil and Suppression.drop?(env_id, r["ts"], id, id)
  end

  defp blank(v), do: if(v in [nil, ""], do: nil, else: v)

  defp wrap("events", row, ctx) do
    groups =
      for {name, i} <- ctx[:groups] || %{},
          key = blank(row["group_#{i}"]),
          into: %{},
          do: {name, key}

    Rows.wrap("events", "events" |> mask(row, ctx[:mask]) |> Map.put("groups", groups))
  end

  defp wrap(kind, row, ctx), do: Rows.wrap(kind, mask(kind, row, ctx[:mask]))

  @doc "What the PII-tagged `keys` cover: these and the click ids of a tagged URL, and the promoted `events` columns."
  @spec covered(Enumerable.t()) :: %{keys: MapSet.t(), columns: MapSet.t()}
  def covered(keys) do
    columns = for k <- keys, c = Prop.column(k), c <- [c | Map.get(@derived, c, [])], do: c
    clicks = if "url" in columns, do: Enrich.click_ids(), else: []
    %{keys: MapSet.union(MapSet.new(keys), MapSet.new(clicks)), columns: MapSet.new(columns)}
  end

  @doc "Whether property `name` shows a value that `covered/1` covers, under any of its names."
  @spec covered?(String.t(), map()) :: boolean()
  def covered?(name, %{keys: keys, columns: columns}),
    do: name in keys or Prop.column(name) in columns

  defp mask(_kind, row, nil), do: row

  defp mask("events", row, mask) do
    row
    |> Map.put("ip", "::")
    |> Map.update("properties", %{}, &masked(&1, fn k -> covered?(k, mask) end))
    |> Map.update("user_set", "", &user_set(&1, mask))
    |> blanked(mask.columns)
  end

  # an imported "[pii]" would overwrite what the other side knows of the user
  defp mask("users", row, mask) do
    row
    |> Map.update("properties", %{}, &Map.reject(&1, fn {k, _} -> covered?(k, mask) end))
    |> blanked(for {name, c} <- @from_events, c in mask.columns, do: name)
  end

  defp mask(_otel, row, %{keys: keys, policy: policy}) do
    row
    |> Map.new(fn
      {k, v} when k in ["attrs", "resource_attrs"] ->
        {k, attributes(v, keys, policy)}

      {k, v} when k in ["body", "name", "status_message", "events", "links"] and is_binary(v) ->
        {k, PII.mask(v, policy)}

      other ->
        other
    end)
    |> Map.merge(identity(row))
  end

  # empty, not "[pii]": the importing side would take that for a URL or a country
  defp blanked(row, columns),
    do: Enum.reduce(columns, row, &if(is_map_key(&2, &1), do: Map.put(&2, &1, ""), else: &2))

  defp identity(row),
    do:
      Map.take(
        %{
          "distinct_id" => "",
          "user_id" => "00000000-0000-0000-0000-000000000000",
          "session_id" => "00000000-0000-0000-0000-000000000000"
        },
        Map.keys(row)
      )

  # JSON text in spans and logs, a map in metrics
  defp attributes(v, keys, policy) when is_binary(v) do
    case Jason.decode(v) do
      {:ok, m} when is_map(m) -> m |> attributes(keys, policy) |> Jason.encode!()
      _ -> PII.mask(v, policy)
    end
  end

  # gone, not "[pii]": the importing side links rows to people by these
  defp attributes(m, keys, policy) when is_map(m),
    do: m |> Map.drop(TraceQL.identity_keys()) |> masked(&(&1 in keys)) |> PII.mask(policy)

  defp attributes(v, _keys, _policy), do: v

  defp masked(props, tagged?) when is_map(props),
    do: Map.new(props, fn {k, v} -> {k, if(tagged?.(k), do: @masked, else: v)} end)

  defp masked(v, _tagged?), do: v

  # `{"set": {…}, "set_once": {…}, "unset": […]}`
  defp user_set(text, mask) when is_binary(text) and text != "" do
    case Jason.decode(text) do
      {:ok, %{} = m} ->
        m
        |> Map.new(fn {k, v} ->
          {k, if(is_map(v), do: Map.reject(v, fn {p, _} -> covered?(p, mask) end), else: v)}
        end)
        |> Jason.encode!()

      _ ->
        ""
    end
  end

  defp user_set(_text, _mask), do: ""
end
