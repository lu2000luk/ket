defmodule Ket.Crashes.Occurrences do
  @moduledoc """
  Reads the crash occurrences of an environment from ClickHouse `crash_occurrences` (06 §2.12.1): `list/3` (newest
  first, keyset pagination, optionally of some issues) and `get/3` (one occurrence with its normalized payload), and
  for the issue reads (#87) `issue_ids/3` (issues with occurrences matching release / client / tag filters),
  `issue_stats/3` (exact counts of a set of issue ids) and `latest_payloads/3` (the newest event per issue, for the
  grouping-rule preview). Every value is a bound parameter; the database name is checked against `@ident`.
  `FINAL` collapses a retried insert that is not merged yet. Occurrences ingested before grouping have the zero
  `issue_id`.

  `opts`: `:conn` (default `:read`), `:database` (default `ket`), `:mask_pii` (true: `distinct_id` and the
  payload's `user` ids become nil and its breadcrumbs lose their free-form `data`, for callers without `pii:read`,
  06 §5.4.3).
  """

  alias Ket.Error

  @ident ~r/\A[A-Za-z_][A-Za-z0-9_]{0,62}\z/
  @max_limit 200

  @columns """
  toString(uuid), toUnixTimestamp64Milli(ts), toUnixTimestamp64Milli(received_at), release, platform, level,
  handled, exception_type, message, os, os_version, device_model, app_version, distinct_id, toString(user_id),
  toString(session_id), identity_verified, toString(issue_id), priority, trace_id
  """

  @doc """
  Occurrences of `env_id`, newest `ts` first. `filters`: `from` / `to` (DateTime, `[from, to)` of `ts`),
  `platform`, `level`, `release`, `issue_ids` (`iss_` ids; an issue with its merged ones), `user_uuid` (one
  user's crashes, the UUID of a `usr_` id), `limit` (1..200,
  default 50), `after` (the previous page's `next`).
  `{:ok, %{occurrences: [...], next: cursor | nil}}`.
  """
  @spec list(String.t(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def list(env_id, filters, opts \\ []) do
    limit = min(filters[:limit] || 50, @max_limit)

    with {:ok, env} <- env_uuid(env_id),
         {:ok, db} <- database(opts),
         {:ok, cursor} <- cursor(filters[:after]) do
      {conds, params} =
        [
          {filters[:from], "ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC')", "from", &ms/1},
          {filters[:to], "ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')", "to", &ms/1},
          {filters[:platform], "platform = {platform:String}", "platform", & &1},
          {filters[:level], "level = {level:String}", "level", & &1},
          {filters[:release], "release = {release:String}", "release", & &1},
          {filters[:issue_ids], "issue_id IN {issues:Array(UUID)}", "issues", &issue_uuids/1},
          {filters[:user_uuid], "user_id = {user:UUID}", "user", & &1}
        ]
        |> Enum.reject(fn {v, _, _, _} -> is_nil(v) end)
        |> Enum.reduce({[], %{"env" => env}}, fn {v, clause, name, cast}, {cs, p} ->
          {[clause | cs], Map.put(p, name, cast.(v))}
        end)

      {conds, params} = seek(cursor, conds, params)

      where = Enum.join(["env_id = {env:UUID}" | conds], " AND ")

      sql = """
      SELECT #{select()} FROM #{db}.crash_occurrences FINAL WHERE #{where}
      ORDER BY ts DESC, uuid DESC LIMIT {limit:UInt32}
      """

      with {:ok, rows} <- query(opts, sql, Map.put(params, "limit", limit + 1)),
           do: {:ok, page(rows, limit, opts)}
    end
  end

  defp page(rows, limit, opts) do
    page = rows |> Enum.take(limit) |> Enum.map(&row(&1, opts))
    next = if length(rows) > limit, do: encode_cursor(List.last(page))
    %{occurrences: page, next: next}
  end

  defp seek(nil, conds, params), do: {conds, params}

  defp seek({at, uuid}, conds, params),
    do:
      {["(ts, uuid) < (fromUnixTimestamp64Milli({c_ts:Int64}, 'UTC'), {c_id:UUID})" | conds],
       Map.merge(params, %{"c_ts" => at, "c_id" => uuid})}

  @doc "One occurrence of `env_id` by its event id (UUID), with `payload` (the normalized event)."
  @spec get(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def get(env_id, id, opts \\ []) do
    with {:ok, env} <- env_uuid(env_id),
         {:ok, db} <- database(opts),
         {:ok, uuid} <- uuid(id) do
      sql = """
      -- hex: `Ch` decodes String columns as UTF-8 (invalid bytes replaced), the zstd payload is binary
      SELECT #{select()}, hex(payload) FROM #{db}.crash_occurrences FINAL
      WHERE env_id = {env:UUID} AND uuid = {id:UUID} LIMIT 1
      """

      case query(opts, sql, %{"env" => env, "id" => uuid}) do
        {:ok, [r]} ->
          {fields, [payload]} = Enum.split(r, -1)
          {:ok, Map.put(row(fields, opts), :payload, payload(payload, opts))}

        {:ok, []} ->
          {:error, Error.new(:not_found, "crash occurrence not found")}

        error ->
          error
      end
    end
  end

  defp select, do: String.trim(@columns)

  defp query(opts, sql, params) do
    case Ket.Analytics.query({sql, params}, conn: Keyword.get(opts, :conn, :read)) do
      {:ok, %{rows: rows}} -> {:ok, rows}
      {:error, e} -> {:error, Error.ch_unavailable(__MODULE__, e)}
    end
  catch
    :exit, e -> {:error, Error.ch_unavailable(__MODULE__, {:exit, e})}
  end

  defp row(
         [
           id,
           ts,
           received,
           release,
           platform,
           level,
           handled,
           type,
           message,
           os,
           os_v,
           model,
           app_v,
           distinct,
           user,
           session,
           verified,
           issue,
           priority,
           trace
         ],
         opts
       ) do
    %{
      id: id,
      ts: DateTime.from_unix!(ts, :millisecond),
      received_at: DateTime.from_unix!(received, :millisecond),
      release: release,
      platform: platform,
      level: level,
      handled: handled == 1,
      exception_type: type,
      message: message,
      os: os,
      os_version: os_v,
      device_model: model,
      app_version: app_v,
      distinct_id: if(opts[:mask_pii], do: nil, else: distinct),
      user_id: user,
      session_id: session,
      identity_verified: verified == 1,
      issue_id: issue_id(issue),
      priority: priority,
      trace_id: if(trace == "", do: nil, else: trace)
    }
  end

  @zero "00000000-0000-0000-0000-000000000000"

  defp issue_id(@zero), do: nil
  defp issue_id(uuid), do: Ket.ID.encode("iss", Ecto.UUID.dump!(uuid))

  defp issue_uuids(ids),
    do: for(id <- ids, {:ok, bin} <- [Ket.ID.decode(id, "iss")], do: Ecto.UUID.load!(bin))

  @doc """
  The `iss_` ids (at most 10 000) with occurrences of `env_id` since `since` matching `filters`: `release`,
  `client_id` (`cli_`), `tags` (`[{key, value}]`, all must match).
  """
  @spec issue_ids(String.t(), map(), keyword()) :: {:ok, [String.t()]} | {:error, Error.t()}
  def issue_ids(env_id, filters, opts \\ []) do
    with {:ok, env} <- env_uuid(env_id),
         {:ok, db} <- database(opts) do
      tags = Enum.with_index(filters[:tags] || [])

      {conds, params} =
        Enum.reduce(tags, {[], %{}}, fn {{k, v}, i}, {cs, p} ->
          {[
             "JSONExtractString(toJSONString(properties), {tk#{i}:String}) = {tv#{i}:String}" | cs
           ], Map.merge(p, %{"tk#{i}" => k, "tv#{i}" => v})}
        end)

      {conds, params} =
        [
          {filters[:release], "release = {release:String}", "release"},
          {client(filters[:client_id]), "client_id = {client:UUID}", "client"}
        ]
        |> Enum.reject(fn {v, _, _} -> is_nil(v) end)
        |> Enum.reduce({conds, params}, fn {v, c, n}, {cs, p} -> {[c | cs], Map.put(p, n, v)} end)

      where =
        Enum.join(
          ["env_id = {env:UUID}", "ts >= fromUnixTimestamp64Milli({since:Int64}, 'UTC')" | conds],
          " AND "
        )

      sql = """
      SELECT DISTINCT toString(issue_id) FROM #{db}.crash_occurrences WHERE #{where} LIMIT 10000
      """

      params = Map.merge(params, %{"env" => env, "since" => ms(filters[:since])})

      with {:ok, rows} <- query(opts, sql, params),
           do: {:ok, for([u] <- rows, u != @zero, do: issue_id(u))}
    end
  end

  defp client(nil), do: nil

  defp client(id) do
    case Ket.ID.decode(id, "cli") do
      {:ok, bin} -> Ecto.UUID.load!(bin)
      :error -> @zero
    end
  end

  @doc """
  Exact counts over `issue_ids` (one issue and the issues merged into it) of `env_id`: `occurrences`, `users`,
  `occurrences_24h`, `users_24h`, `latest_id` (the newest occurrence) and `hourly` (`[%{hour, occurrences}]` of the
  last 24 h).
  """
  @spec issue_stats(String.t(), [String.t()], keyword()) :: {:ok, map()} | {:error, Error.t()}
  def issue_stats(env_id, issue_ids, opts \\ []) do
    with {:ok, env} <- env_uuid(env_id),
         {:ok, db} <- database(opts) do
      params = %{"env" => env, "issues" => issue_uuids(issue_ids)}
      day = "ts >= now64(3) - INTERVAL 1 DAY"
      user = "user_id != toUUID('#{@zero}')"

      totals = """
      SELECT uniqExact(uuid), uniqExactIf(user_id, #{user}), uniqExactIf(uuid, #{day}),
             uniqExactIf(user_id, #{user} AND #{day}), toString(argMax(uuid, ts))
      FROM #{db}.crash_occurrences WHERE env_id = {env:UUID} AND issue_id IN {issues:Array(UUID)}
      """

      hourly = """
      SELECT toUnixTimestamp(toStartOfHour(ts)), uniqExact(uuid)
      FROM #{db}.crash_occurrences
      WHERE env_id = {env:UUID} AND issue_id IN {issues:Array(UUID)} AND #{day}
      GROUP BY 1 ORDER BY 1
      """

      with {:ok, [[n, users, n24, users24, latest]]} <- query(opts, totals, params),
           {:ok, hours} <- query(opts, hourly, params) do
        {:ok,
         %{
           occurrences: n,
           users: users,
           occurrences_24h: n24,
           users_24h: users24,
           latest_id: if(n > 0, do: latest),
           hourly: for([h, c] <- hours, do: %{hour: DateTime.from_unix!(h), occurrences: c})
         }}
      end
    end
  end

  @doc """
  Occurrence counts per issue and time bucket (the issue list sparkline, #103): `period` `"24h"` (24 hourly
  buckets, the current hour last) or `"14d"` (14 UTC days, today last). `{:ok, %{buckets: [DateTime],
  series: %{iss_id => [count]}}}`, every requested id with one count per bucket (zeros filled).
  shortcut: occurrences grouped before a merge stay on the merged issue's id, so a target's sparkline counts only
  its own; upgrade by passing the merged ids too if merge-heavy envs need it.
  """
  @spec issue_trends(String.t(), [String.t()], String.t(), keyword()) ::
          {:ok, map()} | {:error, Error.t()}
  def issue_trends(env_id, issue_ids, period, opts \\ []) do
    with {:ok, env} <- env_uuid(env_id),
         {:ok, db} <- database(opts) do
      {step, unit, n} =
        if period == "14d", do: {86_400, "toStartOfDay", 14}, else: {3600, "toStartOfHour", 24}

      now = DateTime.to_unix(Keyword.get(opts, :now, DateTime.utc_now()))
      last = now - rem(now, step)
      first = last - (n - 1) * step

      sql = """
      SELECT toString(issue_id), toUnixTimestamp(#{unit}(ts, 'UTC')), uniqExact(uuid)
      FROM #{db}.crash_occurrences
      WHERE env_id = {env:UUID} AND issue_id IN {issues:Array(UUID)}
        AND ts >= fromUnixTimestamp64Milli({since:Int64}, 'UTC')
      GROUP BY 1, 2
      """

      params = %{"env" => env, "issues" => issue_uuids(issue_ids), "since" => first * 1000}

      with {:ok, rows} <- query(opts, sql, params),
           do: {:ok, trend_series(rows, issue_ids, Enum.map(0..(n - 1), &(first + &1 * step)))}
    end
  end

  # dense counts per requested id and bucket start (epoch s)
  defp trend_series(rows, issue_ids, starts) do
    counts = Map.new(rows, fn [id, b, c] -> {{issue_id(id), b}, c} end)
    row = fn id -> Enum.map(starts, &Map.get(counts, {id, &1}, 0)) end

    %{
      buckets: Enum.map(starts, &DateTime.from_unix!/1),
      series: Map.new(issue_ids, &{&1, row.(&1)})
    }
  end

  @doc """
  The value distribution of an issue's occurrences over the last `days` (opts, default 30): the columns `release`,
  `os`, `device_model`, `app_version`, `platform` and `country_code` plus every SDK tag (`properties`), each key's
  10 most frequent values. `{:ok, %{total, tags: [%{key, values: [%{value, count}]}]}}`,
  keys sorted, empty values left out.
  """
  # SDK tags are untrusted and may be unique per event (trace ids): cap the (key, value) groups so the Tags tab
  # stays bounded; past the cap new values are dropped and counts of the kept ones stay exact. `count()` over
  # `uniqExact(uuid)`: one small state per group; a retried insert not merged yet counts twice.
  @tag_groups 100_000
  @spec issue_tags(String.t(), [String.t()], keyword()) :: {:ok, map()} | {:error, Error.t()}
  def issue_tags(env_id, issue_ids, opts \\ []) do
    with {:ok, env} <- env_uuid(env_id),
         {:ok, db} <- database(opts) do
      days = Keyword.get(opts, :days, 30)

      where =
        "env_id = {env:UUID} AND issue_id IN {issues:Array(UUID)} AND ts >= now64(3) - INTERVAL {days:UInt32} DAY"

      cols = ~w(release os device_model app_version platform country_code)
      fixed = Enum.map_join(cols, ", ", &"('#{&1}', toString(#{&1}))")

      sql = """
      SELECT kv.1 AS k, kv.2 AS v, count() AS c FROM #{db}.crash_occurrences
      ARRAY JOIN arrayConcat([#{fixed}],
        CAST(JSONExtractKeysAndValues(toJSONString(properties), 'String'), 'Array(Tuple(String, String))')) AS kv
      WHERE #{where} AND kv.2 != ''
      GROUP BY k, v ORDER BY k, c DESC, v LIMIT 10 BY k
      SETTINGS max_rows_to_group_by = #{@tag_groups}, group_by_overflow_mode = 'any'
      """

      total = "SELECT uniqExact(uuid) FROM #{db}.crash_occurrences WHERE #{where}"
      params = %{"env" => env, "issues" => issue_uuids(issue_ids), "days" => days}

      with {:ok, [[n]]} <- query(opts, total, params),
           {:ok, rows} <- query(opts, sql, params),
           do: {:ok, %{total: n, tags: rows |> Enum.chunk_by(&hd/1) |> Enum.map(&tag_row/1)}}
    end
  end

  defp tag_row([[k | _] | _] = vs),
    do: %{key: k, values: for([_, v, c] <- vs, do: %{value: v, count: c})}

  @doc """
  The alert evaluator's counts (06 §2.10, approximate: rows still in the batcher are not counted) for `issue_ids`
  of `env_id`: `%{issue_id => %{day, users_day, hour, week, windows: %{{"count" | "users", window_s} => n}}}` over
  the last 7 days, and the first `ts` (epoch ms) of each `{issue_id, release}` in `releases`, for
  `ctx.issue.newInRelease`. `windows` are `{kind, seconds}` pairs (integers, at most 7 days).
  """
  @spec alert_counts(
          String.t(),
          [String.t()],
          [{String.t(), pos_integer()}],
          [String.t()],
          keyword()
        ) ::
          {:ok, map(), map()} | {:error, Error.t()}
  def alert_counts(env_id, issue_ids, windows, releases, opts \\ []) do
    with {:ok, env} <- env_uuid(env_id),
         {:ok, db} <- database(opts) do
      params = %{"env" => env, "issues" => issue_uuids(issue_ids), "releases" => releases}
      extra = Enum.map(windows, &window_column/1)

      sql = """
      SELECT toString(issue_id), #{window_column({"count", 86_400})}, #{window_column({"users", 86_400})},
             #{window_column({"count", 3600})}, count()#{Enum.map_join(extra, "", &(", " <> &1))}
      FROM #{db}.crash_occurrences
      WHERE env_id = {env:UUID} AND issue_id IN {issues:Array(UUID)} AND #{since(604_800)}
      GROUP BY issue_id
      """

      first = """
      SELECT toString(issue_id), release, toUnixTimestamp64Milli(min(ts)) FROM #{db}.crash_occurrences
      WHERE env_id = {env:UUID} AND issue_id IN {issues:Array(UUID)} AND release IN {releases:Array(String)}
      GROUP BY issue_id, release
      """

      with {:ok, rows} <- query(opts, sql, params),
           {:ok, firsts} <- firsts(opts, first, params, releases) do
        counts = Map.new(rows, &count_row(&1, windows))
        {:ok, counts, Map.new(firsts, &first_row/1)}
      end
    end
  end

  # windows are validated integers (≤ 7 days), never caller text
  defp since(s) when is_integer(s) and s > 0 and s <= 604_800,
    do: "ts >= now64(3) - INTERVAL #{s} SECOND"

  defp window_column({"users", w}),
    do: "uniqIf(user_id, user_id != toUUID('#{@zero}') AND #{since(w)})"

  defp window_column({_count, w}), do: "countIf(#{since(w)})"

  defp firsts(_opts, _sql, _params, []), do: {:ok, []}
  defp firsts(opts, sql, params, _releases), do: query(opts, sql, params)

  defp first_row([id, rel, at]), do: {{issue_id(id), rel}, at}

  defp count_row([id, day, users, hour, week | rest], windows),
    do:
      {issue_id(id),
       %{
         day: day,
         users_day: users,
         hour: hour,
         week: week,
         windows: Map.new(Enum.zip(windows, rest))
       }}

  @doc "The newest normalized event of each issue of `env_id` seen since `since` (at most `limit`, default 1000)."
  @spec latest_payloads(String.t(), DateTime.t(), keyword()) ::
          {:ok, [{String.t(), map()}]} | {:error, Error.t()}
  def latest_payloads(env_id, since, opts \\ []) do
    with {:ok, env} <- env_uuid(env_id),
         {:ok, db} <- database(opts) do
      sql = """
      SELECT toString(issue_id), hex(argMax(payload, ts)) FROM #{db}.crash_occurrences
      WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({since:Int64}, 'UTC')
        AND issue_id != toUUID('#{@zero}')
      GROUP BY issue_id LIMIT {limit:UInt32}
      """

      params = %{"env" => env, "since" => ms(since), "limit" => Keyword.get(opts, :limit, 200)}

      with {:ok, rows} <- query(opts, sql, params),
           do: {:ok, for([id, hex] <- rows, do: {issue_id(id), payload(hex, mask_pii: false)})}
    end
  end

  defp payload(hex, opts) do
    # the column is the normalized event JSON as Ket.Ingest.Rows writes it (uncompressed)
    event =
      case hex |> Base.decode16!() |> Jason.decode() do
        {:ok, %{} = e} -> e
        _ -> %{}
      end

    if opts[:mask_pii] == true, do: mask(event), else: event
  rescue
    _ -> %{}
  end

  defp mask(event) do
    event =
      if is_map(event["user"]),
        do: Map.put(event, "user", Map.new(event["user"], fn {k, _} -> {k, nil} end)),
        else: event

    # breadcrumb `data` holds console arguments, form values and request bodies the SDK captured
    case event["breadcrumbs"] do
      crumbs when is_list(crumbs) ->
        Map.put(event, "breadcrumbs", Enum.map(crumbs, &drop_data/1))

      _ ->
        event
    end
  end

  defp drop_data(%{} = crumb), do: Map.delete(crumb, "data")
  defp drop_data(crumb), do: crumb

  defp encode_cursor(%{ts: ts, id: id}),
    do: Base.url_encode64("#{DateTime.to_unix(ts, :millisecond)}:#{id}", padding: false)

  defp cursor(nil), do: {:ok, nil}

  defp cursor(s) when is_binary(s) do
    with {:ok, raw} <- Base.url_decode64(s, padding: false),
         [ms, id] <- String.split(raw, ":", parts: 2),
         {at, ""} <- Integer.parse(ms),
         {:ok, uuid} <- uuid(id) do
      {:ok, {at, uuid}}
    else
      _ -> {:error, Error.new(:invalid_input, "invalid after cursor")}
    end
  end

  defp uuid(s) do
    case Ecto.UUID.cast(s) do
      {:ok, u} -> {:ok, u}
      :error -> {:error, Error.new(:not_found, "crash occurrence not found")}
    end
  end

  defp ms(%DateTime{} = at), do: DateTime.to_unix(at, :millisecond)

  defp env_uuid(env_id) do
    with {:ok, bin} <- Ket.ID.decode(env_id, "env"), {:ok, uuid} <- Ecto.UUID.load(bin) do
      {:ok, uuid}
    else
      _ -> {:error, Error.new(:invalid_id, "invalid environment id")}
    end
  end

  defp database(opts) do
    db = Keyword.get(opts, :database, "ket")
    if db =~ @ident, do: {:ok, db}, else: {:error, Error.new(:internal, "invalid database name")}
  end
end
