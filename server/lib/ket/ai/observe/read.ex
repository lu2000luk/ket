defmodule Ket.AI.Observe.Read do
  @moduledoc """
  ClickHouse reads behind the `ai_requests.*` and `ai_spend.query` Ops (04 §18.1) and the body lifecycle: every
  value is a bound parameter. `opts`: `:conn` (default `:read`; deletes use `:write_conn`, default
  `:write`), `:mask_pii` (true: `app_user_id` and body strings are masked, OD-26).
  """
  alias Ket.AI.Redact
  alias Ket.Error

  @max_limit 200
  @zero "00000000-0000-0000-0000-000000000000"

  @columns """
  toString(uuid), toUnixTimestamp64Milli(ts), status, http_status, error_code, requested_model, resolved_model,
  toString(provider_connection_id), provider, api_type, toString(key_id), key_kind, toString(user_id), app_user_id,
  conversation_id, message_id, stream, input_tokens, output_tokens, cache_read_tokens, tokens_cache_write_5m,
  tokens_cache_write_1h, reasoning_tokens, cost_micros, upstream_cost_micros, usage_estimated, latency_ms, ttft_ms,
  ket_overhead_us, attempts, finish_reason, abort_action, ingress_format, egress_format, route_reason, client,
  trace_id, log_level, log_level_source, body_key, toJSONString(properties), model_kind, units_audio_s_in,
  units_audio_s_out, app, insured, provider_cost_micros, toString(alias_id), model_alias, origin, purpose,
  error_message, toString(script_version), toString(invocation_id)
  """

  @filters [
    {:status, "status = {status:String}", "String"},
    {:provider_id, "provider_connection_id = {provider_id:UUID}", "UUID"},
    {:upstream_model, "resolved_model = {upstream_model:String}", "String"},
    {:requested_model, "requested_model = {requested_model:String}", "String"},
    {:key_id, "key_id = {key_id:UUID}", "UUID"},
    {:alias_id, "alias_id = {alias_id:UUID}", "UUID"},
    {:user_id, "user_id = {user_id:UUID}", "UUID"},
    {:conversation_id, "conversation_id = {conversation_id:String}", "String"},
    {:log_level, "log_level = {log_level:String}", "String"},
    {:app, "app = {app:String}", "String"},
    {:origin, "origin = {origin:String}", "String"},
    {:invocation_id, "invocation_id = {invocation_id:UUID}", "UUID"}
  ]
  @prefixes %{
    provider_id: "prv",
    key_id: "key",
    user_id: "usr",
    alias_id: "mdl",
    invocation_id: "inv"
  }

  @doc """
  Requests of `env_id`, newest first. `filters`: `from`/`to` (DateTime), `status`, `provider_id`,
  `upstream_model`, `requested_model`, `key_id`, `user_id`, `conversation_id`, `log_level`, `app`, `origin`,
  `invocation_id`, `limit` (1..200,
  default 50), `after`. `{:ok, %{requests: [...], next: cursor | nil}}`.
  """
  @spec list(String.t(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def list(env_id, filters, opts \\ []) do
    limit = min(filters[:limit] || 50, @max_limit)

    with {:ok, params} <- filter_params(filters, %{"env" => uuid!(env_id, "env")}),
         {:ok, cursor} <- cursor(filters[:after]) do
      conds =
        for({k, clause, _} <- @filters, Map.has_key?(params, Atom.to_string(k)), do: clause) ++
          range(filters) ++
          if(cursor,
            do: ["(ts, uuid) < (fromUnixTimestamp64Milli({c_ts:Int64}, 'UTC'), {c_id:UUID})"],
            else: []
          )

      params =
        params
        |> put_range(filters)
        |> put_cursor(cursor)
        |> Map.put("limit", limit + 1)

      sql = """
      SELECT #{String.trim(@columns)} FROM ai_requests FINAL
      WHERE #{Enum.join(["env_id = {env:UUID}" | conds], " AND ")}
      ORDER BY ts DESC, uuid DESC LIMIT {limit:UInt32}
      """

      list_page(opts, sql, params, limit)
    end
  end

  defp list_page(opts, sql, params, limit) do
    with {:ok, rows} <- query(opts, sql, params) do
      page = rows |> Enum.take(limit) |> Enum.map(&row(&1, opts))
      next = if length(rows) > limit, do: encode_cursor(List.last(page))
      {:ok, %{requests: page, next: next}}
    end
  end

  defp put_cursor(p, nil), do: p
  defp put_cursor(p, {ts, id}), do: Map.merge(p, %{"c_ts" => ts, "c_id" => id})

  # --- conversations derived from the request rows (owner item 3i) ------------------------------------------------

  @conv_filters [:user_id, :key_id, :alias_id, :provider_id, :conversation_id]

  @doc """
  Conversations derived from `env_id`'s request rows ("Store conversations" off, 04 §9), last seen first: one per
  `conversation_id`, with turns, tokens, cost, prompt-cache hits and savings, the last turn's target, key, alias
  and user, and how it was identified. `filters`: `from` (DateTime, default 30 days ago), `user_id`, `key_id`,
  `alias_id`, `provider_id`, `conversation_id` (one `cnv_` id), `limit` (1..200, default 50), `after`.
  `{:ok, %{conversations: [...], next}}`, each in the shape of a stored conversation with `stored: false`.
  """
  @spec conversations(String.t(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def conversations(env_id, filters, opts \\ []) do
    limit = min(filters[:limit] || 50, @max_limit)
    from = filters[:from] || DateTime.add(DateTime.utc_now(), -30 * 86_400, :second)

    with {:ok, params} <-
           filter_params(Map.take(filters, @conv_filters), %{"env" => uuid!(env_id, "env")}),
         {:ok, cursor} <- conv_cursor(filters[:after]) do
      conds =
        for {k, clause, _} <- @filters,
            k in @conv_filters,
            Map.has_key?(params, Atom.to_string(k)),
            do: clause

      having =
        if cursor, do: "HAVING (last, conversation_id) < ({c_ts:Int64}, {c_id:String})", else: ""

      sql = """
      SELECT conversation_id, toUnixTimestamp64Milli(min(ts)), toUnixTimestamp64Milli(max(ts)) AS last, count(),
        sum(input_tokens), sum(output_tokens), sum(cache_read_tokens), sum(cache_write_tokens),
        sum(greatest(cost_micros, 0)), countIf(cache_read_tokens > 0), sum(cache_savings_micros),
        toString(argMaxIf(user_id, ts, user_id != toUUID('#{@zero}'))),
        toString(argMax(provider_connection_id, ts)), argMax(CAST(provider, 'String'), ts),
        argMax(CAST(resolved_model, 'String'), ts), argMax(CAST(conv_source, 'String'), ts),
        toString(argMax(key_id, ts)), toString(argMax(alias_id, ts))
      FROM ai_requests FINAL
      WHERE #{Enum.join(["env_id = {env:UUID}", "conversation_id != ''", "ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC')" | conds], " AND ")}
      GROUP BY conversation_id #{having}
      ORDER BY last DESC, conversation_id DESC LIMIT {limit:UInt32}
      """

      params =
        params
        |> Map.merge(%{"from" => DateTime.to_unix(from, :millisecond), "limit" => limit + 1})
        |> put_cursor(cursor)

      with {:ok, rows} <- query(opts, sql, params) do
        page = rows |> Enum.take(limit) |> Enum.map(&conversation(&1, env_id))
        {:ok, %{conversations: page, next: conv_next(rows, limit)}}
      end
    end
  end

  defp conv_next(rows, limit) when length(rows) > limit do
    [id, _, last | _] = Enum.at(rows, limit - 1)
    Base.url_encode64("#{last}:#{id}", padding: false)
  end

  defp conv_next(_rows, _limit), do: nil

  defp conv_cursor(nil), do: {:ok, nil}

  defp conv_cursor(c) do
    with {:ok, raw} <- Base.url_decode64(c, padding: false),
         [ts, id] <- String.split(raw, ":", parts: 2),
         {ts, ""} <- Integer.parse(ts) do
      {:ok, {ts, id}}
    else
      _ -> {:error, Error.new(:invalid_input, "after is not a cursor of this list")}
    end
  end

  defp conversation(
         [
           id,
           first,
           last,
           n,
           input,
           output,
           cr,
           cw,
           cost,
           hits,
           saved,
           user,
           prv,
           slug,
           model,
           src,
           key,
           mdl
         ],
         env_id
       ),
       do: %{
         id: id,
         env_id: env_id,
         external_id: nil,
         user_id: enc("usr", user),
         turns: n,
         messages: nil,
         usage: %{
           tokens: input + output + cr + cw,
           input_tokens: input,
           output_tokens: output,
           cache_read_tokens: cr,
           cache_write_tokens: cw,
           cost_micros: cost
         },
         model_override: nil,
         effort_override: nil,
         params_override: %{},
         metadata: %{},
         first_seen_at: DateTime.from_unix!(first, :millisecond),
         last_seen_at: DateTime.from_unix!(last, :millisecond),
         ended_at: nil,
         stored: false,
         identified_by: blank(src),
         provider_id: enc("prv", prv),
         provider: blank(slug),
         upstream_model: blank(model),
         key_id: enc("key", key),
         alias_id: enc("mdl", mdl),
         cache_hits: hits,
         cache_savings_micros: saved
       }

  # --- prompt cache per alias / provider / model (owner item 3i) --------------------------------------------------

  @doc """
  Prompt-cache effect of `env_id`'s chat requests in `[from, to)` grouped by `group_by` (`:alias`, `:provider` or
  `:model`), most expensive first (at most 200 groups): requests, `cache_hits` (requests that read the cache),
  input / cache read / cache write tokens, `savings_micros` (what the reads saved against the uncached input
  price) and `cost_micros`.
  """
  @spec cache(String.t(), map(), keyword()) :: {:ok, [map()]} | {:error, Error.t()}
  def cache(env_id, q, opts \\ []) do
    sql = """
    SELECT #{group_expr(q.group_by, true)} AS g, count(), countIf(cache_read_tokens > 0), sum(input_tokens),
      sum(cache_read_tokens), sum(cache_write_tokens), sum(cache_savings_micros), sum(greatest(cost_micros, 0)) AS c
    FROM ai_requests FINAL
    WHERE env_id = {env:UUID} AND model_kind = 'chat' AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC')
      AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')
    GROUP BY g ORDER BY c DESC, g LIMIT 200
    """

    params = %{
      "env" => uuid!(env_id, "env"),
      "from" => DateTime.to_unix(q.from, :millisecond),
      "to" => DateTime.to_unix(q.to, :millisecond)
    }

    with {:ok, rows} <- query(opts, sql, params) do
      {:ok,
       for [g, n, hits, input, cr, cw, saved, cost] <- rows do
         %{
           group: group_id(q.group_by, g),
           requests: n,
           cache_hits: hits,
           input_tokens: input,
           cache_read_tokens: cr,
           cache_write_tokens: cw,
           savings_micros: saved,
           cost_micros: cost
         }
       end}
    end
  end

  @doc "One request of `env_id` by its `air_` id."
  @spec get(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def get(env_id, request_id, opts \\ []) do
    with {:ok, rid} <- id(request_id, "air", "request_id") do
      sql = """
      SELECT #{String.trim(@columns)} FROM ai_requests FINAL
      WHERE env_id = {env:UUID} AND uuid = {id:UUID}
        AND ts >= fromUnixTimestamp64Milli({lo:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({hi:Int64}, 'UTC')
      LIMIT 1
      """

      # the id is a UUIDv7 made at receipt: its time bounds `ts`, so the lookup reads one day, not the env
      <<ms::48, _::80>> = Ecto.UUID.dump!(rid)
      ms = min(ms, System.os_time(:millisecond))

      params = %{
        "env" => uuid!(env_id, "env"),
        "id" => rid,
        "lo" => ms - 86_400_000,
        "hi" => ms + 86_400_000
      }

      case query(opts, sql, params) do
        {:ok, [r]} -> {:ok, row(r, opts)}
        {:ok, []} -> {:error, Error.new(:not_found, "AI request not found")}
        e -> e
      end
    end
  end

  @doc """
  The stored (redacted) bodies of one request: `%{request, response, response_kind, redactions, expired}` with
  each side decoded (JSON as a term, SSE as text); masked with `mask_pii: true`. `not_found` when none is stored.
  """
  @spec body(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def body(env_id, request_id, opts \\ []) do
    with {:ok, rid} <- id(request_id, "air", "request_id") do
      sql = """
      SELECT hex(request), hex(response), request_ref, response_ref, response_kind, redactions,
        toDateTime(ts) + toIntervalDay(body_retention_days) < now()
      FROM ai_bodies FINAL WHERE env_id = {env:UUID} AND request_id = {id:UUID} LIMIT 1
      """

      case query(opts, sql, %{"env" => uuid!(env_id, "env"), "id" => rid}) do
        {:ok, [[_, _, _, _, _, _, 1]]} ->
          {:error, Error.new(:not_found, "the bodies of this request are past their retention")}

        {:ok, [row]} ->
          bodies(row, opts)

        {:ok, []} ->
          {:error, Error.new(:not_found, "no bodies are stored for this request")}

        e ->
          e
      end
    end
  end

  defp bodies([req, resp, req_ref, resp_ref, kind, redactions, _], opts) do
    with {:ok, req} <- side(req, req_ref),
         {:ok, resp} <- side(resp, resp_ref) do
      mask? = Keyword.get(opts, :mask_pii, true)

      {:ok,
       %{
         request: view(req, :json, mask?),
         response: view(resp, if(kind == "sse", do: :sse, else: :json), mask?),
         response_kind: kind,
         redactions: redactions,
         masked: mask?
       }}
    end
  end

  defp side("", ""), do: {:ok, ""}

  defp side(hex, "") do
    case Base.decode16(hex, case: :mixed) do
      {:ok, z} -> unzstd(z)
      :error -> unavailable()
    end
  end

  defp side(_, ref) do
    case Ket.Storage.get(ref) do
      {:ok, z} -> unzstd(z)
      _ -> {:error, Error.new(:unavailable, "the stored body object is unavailable")}
    end
  end

  defp unzstd(z) do
    {:ok, IO.iodata_to_binary(:zstd.decompress(z))}
  rescue
    _ -> unavailable()
  end

  defp unavailable, do: {:error, Error.new(:unavailable, "the stored body cannot be read")}

  defp view("", _kind, _mask?), do: nil
  defp view(bin, :sse, true), do: Redact.mask_sse(bin)
  defp view(bin, :sse, false), do: bin

  defp view(bin, :json, mask?) do
    term =
      try do
        :json.decode(bin)
      rescue
        _ -> bin
      end

    if mask?, do: Redact.mask(term), else: term
  end

  @doc """
  Spend of `env_id` per `period` window (any `Ket.AI.Window` unit, calendar-aligned in `tz`) in `[from, to)`,
  optionally grouped by `key`, `user`, `alias`, `model`, `provider` or `app`. Minute windows read the raw rows, others the
  15-minute rollup. `{:ok, [%{window_start, group, requests, tokens, cost_micros}]}`, oldest window first.
  """
  @spec spend(String.t(), map(), keyword()) :: {:ok, [map()]} | {:error, Error.t()}
  def spend(env_id, q, opts \\ []) do
    tz = q.tz
    {table, tcol, sums} = spend_source(q.period)

    win = window_expr(q.period, tcol)
    group = group_expr(q[:group_by], table == "ai_requests")

    sql = """
    SELECT toUnixTimestamp(#{win}) AS w, #{group} AS g, #{sums}
    FROM #{table}
    WHERE env_id = {env:UUID} AND #{tcol} >= fromUnixTimestamp64Milli({from:Int64}, 'UTC')
      AND #{tcol} < fromUnixTimestamp64Milli({to:Int64}, 'UTC')
    GROUP BY w, g ORDER BY w, g LIMIT 10000
    """

    params = %{
      "env" => uuid!(env_id, "env"),
      "tz" => tz,
      "from" => DateTime.to_unix(q.from, :millisecond),
      "to" => DateTime.to_unix(q.to, :millisecond)
    }

    with {:ok, rows} <- query(opts, sql, params) do
      {:ok,
       for [w, g, r, t, c] <- rows do
         %{
           window_start: DateTime.from_unix!(w),
           group: group_id(q[:group_by], g),
           requests: r,
           tokens: t,
           cost_micros: c
         }
       end}
    end
  end

  defp spend_source(:minute),
    do:
      {"ai_requests FINAL", "ts",
       "count(), sum(if(insured = 1, 0, toUInt64(input_tokens) + output_tokens + cache_read_tokens + cache_write_tokens)), sum(toUInt64(greatest(cost_micros, 0)))"}

  defp spend_source(_),
    do: {"ai_spend_15m", "bucket", "sum(requests), sum(tokens), sum(cost_micros)"}

  defp group_id(nil, _), do: nil
  defp group_id(_, @zero), do: nil
  defp group_id(:app, ""), do: nil

  defp group_id(by, g) when by in [:key, :user, :alias, :provider] do
    prefix = %{key: "key", user: "usr", alias: "mdl", provider: "prv"}[by]

    case Ecto.UUID.dump(g) do
      {:ok, bin} -> Ket.ID.encode(prefix, bin)
      :error -> g
    end
  end

  defp group_id(_, g), do: g

  # --- endpoint stats (04 §25.4) ----------------------------------------------------------------------------------

  # provider-attributable failures: what uptime counts against a target (a client abort is neither); a provider 4xx
  # other than a timeout or rate limit is the caller's request, not an outage
  @bad "status IN ('error', 'upstream_error') AND (http_status >= 500 OR http_status IN (0, 408, 429))"
  @q "0.5, 0.75, 0.9, 0.95, 0.99"

  @doc """
  Per-target stats of `env_id` from the request rows for `targets` (`[{provider_id, upstream_model}]`), over the
  last 30 minutes and the last 30 days before `now_ms`: `%{{provider_id, model} => %{"30m" => w, "30d" => w}}`,
  `w` = `%{requests, errors, uptime, latency_ms, ttft_ms, throughput}`. `uptime` (percent, nil without requests)
  is the mean over the window's non-empty 5-minute buckets of their success share; `latency_ms` and `ttft_ms`
  (streamed requests) and `throughput` (output tokens per second of generation) are `%{p50, p75, p90, p95, p99}`
  of successful requests (nil without any). Rows exist at log level metadata and full only.
  """
  @spec endpoint_stats(String.t(), [{String.t(), String.t()}], integer(), keyword()) ::
          {:ok, map()} | {:error, Error.t()}
  def endpoint_stats(env_id, targets, now_ms, opts \\ [])
  def endpoint_stats(_env_id, [], _now_ms, _opts), do: {:ok, %{}}

  def endpoint_stats(env_id, targets, now_ms, opts) do
    sql = """
    SELECT p, m, win, sum(n), sum(bad), avg(1 - bad / n), #{nz("quantilesMerge(#{@q})(lat)")},
      #{nz("quantilesMerge(#{@q})(ttft)")}, #{nz("quantilesMerge(#{@q})(tps)")}, sum(ok_n), sum(ttft_n), sum(tps_n)
    FROM (
      SELECT toString(provider_connection_id) AS p, CAST(resolved_model, 'String') AS m, toStartOfFiveMinutes(ts) AS b,
        count() AS n, countIf(#{@bad}) AS bad,
        quantilesStateIf(#{@q})(latency_ms, status = 'ok') AS lat,
        quantilesStateIf(#{@q})(ttft_ms, status = 'ok' AND stream = 1 AND ttft_ms > 0) AS ttft,
        quantilesStateIf(#{@q})(output_tokens * 1000 / greatest(toInt64(upstream_ms) - if(stream = 1, ttft_ms, 0), 1),
          status = 'ok' AND output_tokens > 0) AS tps,
        countIf(status = 'ok') AS ok_n, countIf(status = 'ok' AND stream = 1 AND ttft_ms > 0) AS ttft_n,
        countIf(status = 'ok' AND output_tokens > 0) AS tps_n
      FROM ai_requests FINAL
      WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({since:Int64}, 'UTC')
        AND ts < fromUnixTimestamp64Milli({until:Int64}, 'UTC') AND status != 'client_aborted'
        AND provider_connection_id IN {pids:Array(UUID)} AND resolved_model IN {models:Array(String)}
      GROUP BY p, m, b
    )
    ARRAY JOIN if(b >= toStartOfFiveMinutes(fromUnixTimestamp64Milli({m30:Int64}, 'UTC')), ['30m', '30d'], ['30d'])
      AS win
    GROUP BY p, m, win
    """

    params = %{
      "env" => uuid!(env_id, "env"),
      "since" => now_ms - 30 * 86_400_000,
      "until" => now_ms + 1,
      "m30" => now_ms - 30 * 60_000,
      "pids" => targets |> Enum.map(fn {p, _} -> uuid!(p, "prv") end) |> Enum.uniq(),
      "models" => targets |> Enum.map(&elem(&1, 1)) |> Enum.uniq()
    }

    with {:ok, rows} <- query(opts, sql, params) do
      {:ok,
       Enum.reduce(rows, %{}, fn [p, m, win, n, bad, up, lat, ttft, tps, ok_n, ttft_n, tps_n],
                                 acc ->
         w = %{
           requests: n,
           errors: bad,
           uptime: if(n > 0, do: Float.round(up * 100, 3)),
           latency_ms: quantiles(lat, ok_n),
           ttft_ms: quantiles(ttft, ttft_n),
           throughput: quantiles(tps, tps_n)
         }

         Map.update(acc, {enc("prv", p), m}, %{win => w}, &Map.put(&1, win, w))
       end)}
    end
  end

  # quantiles of an empty set are NaN, which the row decoder cannot represent
  defp nz(expr), do: "arrayMap(x -> if(isFinite(x), x, 0), #{expr})"

  defp quantiles(_q, 0), do: nil

  defp quantiles([p50, p75, p90, p95, p99], _n),
    do: %{p50: r(p50), p75: r(p75), p90: r(p90), p95: r(p95), p99: r(p99)}

  defp quantiles(_q, _n), do: nil

  defp r(v) when is_float(v), do: Float.round(v, 1)
  defp r(v), do: v

  @doc """
  The 5-minute uptime buckets of one target in the 30 days before `now_ms` (non-empty buckets only, oldest first):
  `[%{start, requests, errors}]`.
  """
  @spec uptime_buckets(String.t(), String.t(), String.t(), integer(), keyword()) ::
          {:ok, [map()]} | {:error, Error.t()}
  def uptime_buckets(env_id, provider_id, model, now_ms, opts \\ []) do
    with {:ok, prv} <- id(provider_id, "prv", "provider_id") do
      sql = """
      SELECT toUnixTimestamp(toStartOfFiveMinutes(ts)) AS b, count(), countIf(#{@bad})
      FROM ai_requests FINAL
      WHERE env_id = {env:UUID} AND provider_connection_id = {prv:UUID} AND resolved_model = {model:String}
        AND ts >= fromUnixTimestamp64Milli({since:Int64}, 'UTC') AND status != 'client_aborted'
      GROUP BY b ORDER BY b LIMIT 8700
      """

      params = %{
        "env" => uuid!(env_id, "env"),
        "prv" => prv,
        "model" => model,
        "since" => now_ms - 30 * 86_400_000
      }

      with {:ok, rows} <- query(opts, sql, params),
           do:
             {:ok,
              for(
                [b, n, bad] <- rows,
                do: %{start: DateTime.from_unix!(b), requests: n, errors: bad}
              )}
    end
  end

  defp window_expr(:minute, tcol), do: "toStartOfMinute(#{tcol})"
  defp window_expr(:hour, tcol), do: "toStartOfHour(#{tcol})"
  defp window_expr(:day, tcol), do: "toStartOfDay(#{tcol}, {tz:String})"

  defp window_expr(:week, tcol),
    do: "toDateTime(toStartOfWeek(#{tcol}, 1, {tz:String}), {tz:String})"

  defp window_expr(:month, tcol),
    do: "toDateTime(toStartOfMonth(#{tcol}, {tz:String}), {tz:String})"

  defp window_expr(:year, tcol),
    do: "toDateTime(toStartOfYear(#{tcol}, {tz:String}), {tz:String})"

  # `raw?`: the raw `ai_requests` rows (minute windows), else the rollup with its own column names
  defp group_expr(nil, _raw?), do: "''"
  defp group_expr(:key, _raw?), do: "toString(key_id)"
  defp group_expr(:user, _raw?), do: "toString(user_id)"
  defp group_expr(:alias, _raw?), do: "toString(alias_id)"
  defp group_expr(:model, true), do: "toString(resolved_model)"
  defp group_expr(:model, false), do: "toString(upstream_model)"
  defp group_expr(:provider, true), do: "toString(provider_connection_id)"
  defp group_expr(:provider, false), do: "toString(provider_id)"
  defp group_expr(:app, _raw?), do: "CAST(app, 'String')"

  # --- lifecycle ------------------------------------------------------------------------------------------------

  @doc "Object keys of `user_id`'s stored bodies in `env_id`."
  @spec user_refs(String.t(), String.t(), keyword()) :: {:ok, [String.t()]} | {:error, Error.t()}
  def user_refs(env_id, user_id, opts) do
    with {:ok, u} <- id(user_id, "usr", "user_id") do
      sql = """
      SELECT request_ref, response_ref FROM ai_bodies FINAL
      WHERE env_id = {env:UUID} AND user_id = {user:UUID} AND (request_ref != '' OR response_ref != '')
      """

      with {:ok, rows} <- query(opts, sql, %{"env" => uuid!(env_id, "env"), "user" => u}),
           do: {:ok, for(r <- rows, ref <- r, ref != "", do: ref)}
    end
  end

  @doc "Deletes `user_id`'s `ai_bodies` and `ai_requests` rows in `env_id` (lightweight deletes)."
  @spec delete_user(String.t(), String.t(), keyword()) :: :ok | {:error, Error.t()}
  def delete_user(env_id, user_id, opts) do
    with {:ok, u} <- id(user_id, "usr", "user_id") do
      p = %{"env" => uuid!(env_id, "env"), "user" => u}

      Enum.reduce_while(~w(ai_bodies ai_requests), :ok, &delete_user_rows(&1, &2, opts, p))
    end
  end

  defp delete_user_rows(table, :ok, opts, p) do
    case delete(opts, table, "env_id = {env:UUID} AND user_id = {user:UUID}", p) do
      :ok -> {:cont, :ok}
      e -> {:halt, e}
    end
  end

  @expired "(request_ref != '' OR response_ref != '') AND toDateTime(ts) + toIntervalDay(body_retention_days) < toDateTime({cutoff:Int64}, 'UTC')"

  @doc "Object keys of bodies past their retention at `opts[:cutoff]` (unix seconds, default now)."
  @spec expired_refs(keyword()) :: {:ok, [String.t()]} | {:error, Error.t()}
  def expired_refs(opts) do
    with {:ok, rows} <-
           query(
             opts,
             "SELECT request_ref, response_ref FROM ai_bodies WHERE #{@expired}",
             cutoff(opts)
           ),
         do: {:ok, for(r <- rows, ref <- r, ref != "", do: ref)}
  end

  @doc "Deletes the `ai_bodies` rows whose objects `expired_refs/1` named (pass the same `cutoff`)."
  @spec delete_expired(keyword()) :: :ok | {:error, Error.t()}
  def delete_expired(opts),
    do: delete(opts, "ai_bodies", @expired, cutoff(opts))

  defp cutoff(opts), do: %{"cutoff" => opts[:cutoff] || System.os_time(:second)}

  # --- helpers --------------------------------------------------------------------------------------------------

  defp filter_params(filters, params) do
    Enum.reduce_while(@filters, {:ok, params}, fn {k, _, type}, {:ok, p} ->
      case filter_param(k, filters[k], type) do
        :skip -> {:cont, {:ok, p}}
        {:ok, v} -> {:cont, {:ok, Map.put(p, Atom.to_string(k), v)}}
        e -> {:halt, e}
      end
    end)
  end

  defp filter_param(_k, nil, _type), do: :skip
  defp filter_param(k, v, "UUID"), do: id(v, @prefixes[k], Atom.to_string(k))
  defp filter_param(_k, v, _type), do: {:ok, v}

  defp range(f),
    do:
      if(f[:from], do: ["ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC')"], else: []) ++
        if(f[:to], do: ["ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')"], else: [])

  defp put_range(p, f) do
    p = if f[:from], do: Map.put(p, "from", DateTime.to_unix(f[:from], :millisecond)), else: p
    if f[:to], do: Map.put(p, "to", DateTime.to_unix(f[:to], :millisecond)), else: p
  end

  defp id(v, prefix, field) do
    case Ket.ID.decode(v, prefix) do
      {:ok, bin} -> {:ok, Ecto.UUID.cast!(bin)}
      :error -> {:error, Error.new(:invalid_input, "#{field} is not a #{prefix}_ id")}
    end
  end

  defp uuid!(id, prefix) do
    {:ok, bin} = Ket.ID.decode(id, prefix)
    Ecto.UUID.cast!(bin)
  end

  defp cursor(nil), do: {:ok, nil}

  defp cursor(c) do
    with {:ok, raw} <- Base.url_decode64(c, padding: false),
         [ts, id] <- String.split(raw, ":", parts: 2),
         {ts, ""} <- Integer.parse(ts),
         {:ok, _} <- Ecto.UUID.cast(id) do
      {:ok, {ts, id}}
    else
      _ -> {:error, Error.new(:invalid_input, "after is not a cursor of this list")}
    end
  end

  defp encode_cursor(r) do
    {:ok, {"air", bin}} = Ket.ID.decode(r.id)

    Base.url_encode64("#{DateTime.to_unix(r.ts, :millisecond)}:#{Ecto.UUID.cast!(bin)}",
      padding: false
    )
  end

  defp query(opts, sql, params) do
    case Ket.Analytics.query({sql, params}, conn: Keyword.get(opts, :conn, :read)) do
      {:ok, %{rows: rows}} -> {:ok, rows}
      {:error, _} -> {:error, Error.new(:unavailable, "analytics store unavailable")}
    end
  catch
    :exit, _ -> {:error, Error.new(:unavailable, "analytics store unavailable")}
  end

  defp delete(opts, table, where, params) do
    case Ket.Analytics.delete(table, {where, params},
           conn: Keyword.get(opts, :write_conn, Keyword.get(opts, :conn, :write))
         ) do
      :ok -> :ok
      {:error, _} -> {:error, Error.new(:unavailable, "analytics store unavailable")}
    end
  catch
    :exit, _ -> {:error, Error.new(:unavailable, "analytics store unavailable")}
  end

  defp row(
         [
           id,
           ts,
           status,
           http,
           error,
           model,
           upstream,
           prv,
           slug,
           api_type,
           key,
           key_kind,
           user,
           app_user,
           conv,
           msg,
           stream,
           input,
           output,
           cache_read,
           cw5,
           cw1h,
           reasoning,
           cost,
           upstream_cost,
           estimated,
           latency,
           ttft,
           overhead,
           attempts,
           finish,
           abort,
           ingress,
           egress,
           route,
           client,
           trace,
           level,
           source,
           body_key,
           props,
           model_kind,
           audio_in,
           audio_out,
           app,
           insured,
           provider_cost,
           alias_id,
           alias,
           origin,
           purpose,
           error_message,
           scv,
           inv
         ],
         opts
       ) do
    mask? = Keyword.get(opts, :mask_pii, true)

    %{
      id: enc("air", id),
      ts: DateTime.from_unix!(ts, :millisecond),
      status: status,
      http_status: http,
      error_code: blank(error),
      error_message: blank(error_message),
      requested_model: model,
      upstream_model: upstream,
      provider_id: enc("prv", prv),
      provider_slug: slug,
      api_type: api_type,
      key_id: enc("key", key),
      key_kind: key_kind,
      user_id: enc("usr", user),
      app_user_id: if(mask? or app_user == "", do: nil, else: app_user),
      conversation_id: blank(conv),
      message_id: blank(msg),
      stream: stream == 1,
      usage: %{
        input: input,
        output: output,
        cache_read: cache_read,
        cache_write_5m: cw5,
        cache_write_1h: cw1h,
        reasoning: reasoning,
        audio_seconds_in: seconds(audio_in),
        audio_seconds_out: seconds(audio_out)
      },
      model_kind: model_kind,
      usage_estimated: estimated == 1,
      cost_micros: cost,
      upstream_cost_micros: upstream_cost,
      latency_ms: latency,
      ttft_ms: ttft,
      ket_overhead_us: overhead,
      attempts: attempts,
      finish_reason: blank(finish),
      abort_action: blank(abort),
      ingress_format: ingress,
      egress_format: egress,
      route_reason: route,
      client: blank(client),
      trace_id: blank(trace),
      log_level: level,
      log_level_source: source,
      has_body: body_key != "",
      properties: decode_props(props),
      app: blank(app),
      insured: insured == 1,
      provider_cost_micros: provider_cost,
      alias_id: enc("mdl", alias_id),
      alias: blank(alias),
      origin: origin,
      purpose: blank(purpose),
      script_version: enc("scv", scv),
      invocation_id: enc("inv", inv)
    }
  end

  defp seconds(s) when is_number(s), do: Float.round(s * 1.0, 3)
  defp seconds(_), do: 0.0

  defp decode_props(s) do
    case :json.decode(s) do
      %{} = m -> m
      _ -> %{}
    end
  rescue
    _ -> %{}
  end

  defp blank(""), do: nil
  defp blank(v), do: v

  defp enc(_prefix, @zero), do: nil

  defp enc(prefix, uuid) do
    case Ecto.UUID.dump(uuid) do
      {:ok, bin} -> Ket.ID.encode(prefix, bin)
      :error -> nil
    end
  end
end
