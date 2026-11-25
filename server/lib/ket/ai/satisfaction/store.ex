defmodule Ket.AI.Satisfaction.Store do
  @moduledoc """
  ClickHouse side of satisfaction estimation: rows of `ai_satisfaction_estimates` (04 §17.2, migration 0081) and
  the `$ai_interaction` signals of `events` (02 §3.7). Rows are maps with Ket ids (`env_`, `prj_`, `usr_`, `mdl_`;
  `message_id` / `conversation_id` the `msg_` / `cnv_` text). The newest `ts` of a message wins (ReplacingMergeTree),
  reads use `FINAL`.

  Every function takes `conn` (default `:write` for inserts, `:read` for reads) and `database` (default
  the `KET_CH_URL` database), also read from `config :ket, Ket.AI.Satisfaction` (tests). Read failures are
  `unavailable`.
  """
  alias Ket.Error

  @table "ai_satisfaction_estimates"
  @columns ~w(env_id project_id ts message_id conversation_id user_id alias_id upstream_model msg_ts stage
              model_version score predicted_rating predicted_value confidence top_factors features explicit_rating
              label label_weight judge updates retention_days)
  @types [
    "UUID",
    "UUID",
    "DateTime64(3, 'UTC')",
    "String",
    "String",
    "UUID",
    "UUID",
    "LowCardinality(String)",
    "DateTime64(3, 'UTC')",
    "LowCardinality(String)",
    "LowCardinality(String)",
    "Float32",
    "UInt8",
    "LowCardinality(String)",
    "Float32",
    "Map(LowCardinality(String), Float32)",
    "Map(LowCardinality(String), Float32)",
    "Nullable(UInt8)",
    "Nullable(Float32)",
    "Float32",
    "UInt8",
    "UInt8",
    "UInt16"
  ]
  @zero <<0::128>>
  @retention_days 400
  @select """
  toString(env_id), toString(project_id), toUnixTimestamp64Milli(ts), message_id, conversation_id,
  toString(user_id), toString(alias_id), upstream_model, toUnixTimestamp64Milli(msg_ts), stage, model_version,
  score, predicted_rating, predicted_value, confidence, top_factors, features, explicit_rating, label,
  label_weight, judge, updates
  """
  @max_rows 200_000

  @doc "The row retention (400 days: 90 days of training plus a year of dashboards)."
  def retention_days, do: @retention_days

  # --- writes ---------------------------------------------------------------------------------------------------------

  @doc "Inserts estimate rows (one RowBinary insert)."
  @spec insert([map()], keyword()) :: :ok | {:error, term()}
  def insert(rows, opts \\ [])
  def insert([], _opts), do: :ok

  def insert(rows, opts) do
    data = rows |> Enum.map(&encode/1) |> Ket.Analytics.encode(@types)

    Ket.Analytics.insert_encoded(table(opts), data, columns: @columns, conn: conn(opts, :write))
  end

  defp encode(r), do: encode_message(r) ++ encode_estimate(r)

  defp encode_message(r) do
    [
      uuid(r.env_id),
      uuid(r[:project_id]),
      ms(r[:ts] || System.os_time(:millisecond)),
      r.message_id,
      r[:conversation_id] || "",
      uuid(r[:user_id]),
      uuid(r[:alias_id]),
      r[:upstream_model] || "",
      ms(r[:msg_ts] || r[:ts] || System.os_time(:millisecond)),
      r.stage,
      r.model_version
    ]
  end

  defp encode_estimate(r) do
    [
      r.score / 1,
      r.predicted_rating,
      r[:predicted_value] || "",
      r.confidence / 1,
      floats(r[:top_factors]),
      floats(r[:features]),
      r[:explicit_rating],
      r[:label] && r[:label] / 1,
      (r[:label_weight] || 0) / 1,
      r[:judge] || 0,
      r[:updates] || 0,
      r[:retention_days] || @retention_days
    ]
  end

  defp uuid(nil), do: @zero

  defp uuid(id) do
    case Ket.ID.decode(id) do
      {:ok, {_, bin}} -> bin
      :error -> @zero
    end
  end

  defp ms(%DateTime{} = t), do: t
  defp ms(n) when is_integer(n), do: DateTime.from_unix!(n, :millisecond)

  defp floats(nil), do: %{}
  defp floats(m), do: Map.new(m, fn {k, v} -> {to_string(k), v / 1} end)

  # --- reads ----------------------------------------------------------------------------------------------------------

  @doc "The current row of each of `message_ids` of `env_id`: `%{msg_id => row}`."
  @spec latest(String.t(), [String.t()], keyword()) ::
          {:ok, %{String.t() => map()}} | {:error, Error.t()}
  def latest(_env_id, [], _opts), do: {:ok, %{}}

  def latest(env_id, message_ids, opts) do
    sql = """
    SELECT #{@select} FROM #{table(opts)} FINAL
    WHERE env_id = {env:UUID} AND message_id IN {ids:Array(String)}
    """

    with {:ok, rows} <- query(sql, %{"env" => uuid_text(env_id), "ids" => message_ids}, opts),
         do: {:ok, Map.new(rows, &{&1.message_id, &1})}
  end

  @doc """
  A page of `env_id`'s estimates by message id. Filters: `message_ids`, `conversation_id`, `stage`, `from` / `to`
  (message time, DateTime). `{rows, next}`.
  """
  @spec list(String.t(), map(), keyword()) ::
          {:ok, {[map()], String.t() | nil}} | {:error, Error.t()}
  def list(env_id, f, opts) do
    limit = f[:limit] || 50

    sql = """
    SELECT #{@select} FROM #{table(opts)} FINAL
    WHERE env_id = {env:UUID}
      #{list_filters(f)}
    ORDER BY message_id
    LIMIT {limit:UInt32}
    """

    with {:ok, rows} <- query(sql, list_params(env_id, f, limit), opts) do
      {page, rest} = Enum.split(rows, limit)
      {:ok, {page, if(rest != [], do: List.last(page).message_id)}}
    end
  end

  defp list_filters(f) do
    """
      #{if f[:message_ids], do: "AND message_id IN {ids:Array(String)}"}
      #{if f[:conversation_id], do: "AND conversation_id = {cnv:String}"}
      #{if f[:stage], do: "AND stage = {stage:String}"}
      #{if f[:from], do: "AND msg_ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC')"}
      #{if f[:to], do: "AND msg_ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')"}
      #{if f[:after], do: "AND message_id > {after:String}"}
    """
  end

  defp list_params(env_id, f, limit) do
    %{
      "env" => uuid_text(env_id),
      "ids" => f[:message_ids] || [],
      "cnv" => f[:conversation_id] || "",
      "stage" => f[:stage] || "",
      "from" => unix(f[:from]),
      "to" => unix(f[:to]),
      "after" => f[:after] || "",
      "limit" => limit + 1
    }
  end

  @doc "Labelled current rows of `project_id` with messages since `since`: `[%{features, label, weight, msg_ts}]`."
  @spec labelled(String.t(), DateTime.t(), keyword()) :: {:ok, [map()]} | {:error, Error.t()}
  def labelled(project_id, since, opts) do
    sql = """
    SELECT features, label, label_weight, toUnixTimestamp64Milli(msg_ts)
    FROM #{table(opts)} FINAL
    WHERE project_id = {prj:UUID} AND msg_ts >= fromUnixTimestamp64Milli({since:Int64}, 'UTC')
      AND label IS NOT NULL AND stage != 'provisional'
    LIMIT #{@max_rows}
    """

    with {:ok, rows} <-
           raw(sql, %{"prj" => uuid_text(project_id), "since" => unix(since)}, opts),
         do:
           {:ok,
            for [f, l, w, t] <- rows do
              %{
                features: f,
                label: l / 1,
                weight: if(w > 0, do: w / 1, else: 1.0),
                msg_ts: DateTime.from_unix!(t, :millisecond)
              }
            end}
  end

  @doc "Projects with labelled estimates of messages since `since` (the nightly training and evaluation set)."
  @spec labelled_projects(DateTime.t(), keyword()) :: {:ok, [String.t()]} | {:error, Error.t()}
  def labelled_projects(since, opts) do
    sql = """
    SELECT DISTINCT toString(project_id) FROM #{table(opts)}
    WHERE msg_ts >= fromUnixTimestamp64Milli({since:Int64}, 'UTC') AND label IS NOT NULL
      AND project_id != toUUID('00000000-0000-0000-0000-000000000000')
    LIMIT 100000
    """

    with {:ok, rows} <- raw(sql, %{"since" => unix(since)}, opts),
         do: {:ok, for([p] <- rows, do: id_of("prj", p))}
  end

  @doc """
  The `$ai_interaction` signals of `message_ids` (env `env_id`) sent since `since_ms`:
  `%{msg_id => [%{"signal", "value", "chars", "ms", "ms_after_end", "ts", "received"}]}`.
  """
  @spec signals(String.t(), [String.t()], integer(), keyword()) ::
          {:ok, map()} | {:error, Error.t()}
  def signals(_env_id, [], _since, _opts), do: {:ok, %{}}

  def signals(env_id, message_ids, since_ms, opts) do
    sql = """
    SELECT m, sig, val, chars, ms, mae, toUnixTimestamp64Milli(ts), toUnixTimestamp64Milli(received_at) FROM (
      SELECT ts, received_at,
        ifNull(properties.`$ai_message_id`::Nullable(String), '') AS m,
        ifNull(properties.signal::Nullable(String), '') AS sig,
        ifNull(properties.value::Nullable(String), '') AS val,
        ifNull(properties.chars::Nullable(Float64), 0) AS chars,
        ifNull(properties.ms::Nullable(Float64), 0) AS ms,
        ifNull(properties.ms_after_end::Nullable(Float64), 0) AS mae
      FROM #{db(opts)}.events
      WHERE env_id = {env:UUID} AND event = '$ai_interaction'
        AND ts >= fromUnixTimestamp64Milli({since:Int64}, 'UTC')
    )
    WHERE m IN {ids:Array(String)}
    LIMIT #{@max_rows}
    """

    params = %{"env" => uuid_text(env_id), "ids" => message_ids, "since" => since_ms}

    with {:ok, rows} <- raw(sql, params, opts) do
      {:ok,
       Enum.group_by(
         rows,
         &hd/1,
         fn [_m, sig, val, chars, ms, mae, ts, rec] ->
           %{
             "signal" => sig,
             "value" => value(val),
             "chars" => chars,
             "ms" => ms,
             "ms_after_end" => mae,
             "ts" => ts,
             "received" => rec
           }
         end
       )}
    end
  end

  # ratings arrive as numbers, thumbs and sentiments as strings
  defp value(v) do
    case Float.parse(v) do
      {f, ""} -> f
      _ -> v
    end
  end

  @doc """
  Messages whose window closed by time (04 §13.3: still `provisional` `window_ms` after the response, within 2 days):
  `[{env_id, msg_id}]`, at most `limit`.
  """
  @spec due(non_neg_integer(), pos_integer(), keyword()) ::
          {:ok, [{String.t(), String.t()}]} | {:error, Error.t()}
  def due(window_ms, limit, opts) do
    sql = """
    SELECT toString(env_id), message_id FROM #{table(opts)} FINAL
    WHERE stage = 'provisional'
      AND msg_ts < now64(3, 'UTC') - toIntervalMillisecond({w:UInt64})
      AND msg_ts > now64(3, 'UTC') - INTERVAL 2 DAY
    ORDER BY msg_ts
    LIMIT {limit:UInt32}
    """

    with {:ok, rows} <- raw(sql, %{"w" => window_ms, "limit" => limit}, opts),
         do: {:ok, for([e, m] <- rows, do: {env_id(e), m})}
  end

  @doc """
  Late signals (04 §13.3): estimated messages (`final`/`updated`, fewer than `max_updates` updates, within 2 days)
  with an `$ai_interaction` received after their estimate. `[{env_id, msg_id}]`, at most `limit`.
  """
  @spec late(pos_integer(), pos_integer(), keyword()) ::
          {:ok, [{String.t(), String.t()}]} | {:error, Error.t()}
  def late(max_updates, limit, opts) do
    sql = """
    SELECT toString(s.env_id), s.message_id FROM (
      SELECT env_id, message_id, ts FROM #{table(opts)} FINAL
      WHERE stage IN ('final', 'updated') AND updates < {max:UInt8} AND msg_ts > now64(3, 'UTC') - INTERVAL 2 DAY
    ) AS s
    INNER JOIN (
      SELECT env_id, ifNull(properties.`$ai_message_id`::Nullable(String), '') AS m, max(received_at) AS r
      FROM #{db(opts)}.events
      WHERE event = '$ai_interaction' AND ts > now64(3, 'UTC') - INTERVAL 3 DAY
        AND received_at > now64(3, 'UTC') - INTERVAL 2 DAY
      GROUP BY env_id, m
    ) AS e ON e.env_id = s.env_id AND e.m = s.message_id
    WHERE e.r > s.ts
    LIMIT {limit:UInt32}
    """

    with {:ok, rows} <- raw(sql, %{"max" => max_updates, "limit" => limit}, opts),
         do: {:ok, for([e, m] <- rows, do: {env_id(e), m})}
  end

  @doc """
  Aggregates of `env_id`'s current estimates with messages in `[from, to)` (04 §13.5), grouped by `group`
  (`none | alias | model | day | stage | model_version`): count, mean score, labels and mean label, the predicted
  rating distribution (1..5) and the signal funnel (copy, regenerate, abandon rates); plus the 10 worst conversations.
  """
  @spec summary(String.t(), DateTime.t(), DateTime.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, Error.t()}
  def summary(env_id, from, to, group, opts) do
    g = group_column(group)

    where = """
    WHERE env_id = {env:UUID} AND msg_ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC')
      AND msg_ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')
    """

    groups = """
    SELECT #{g} AS g, count(), avg(score), countIf(label IS NOT NULL), avgIf(label, label IS NOT NULL),
      [countIf(predicted_rating = 1), countIf(predicted_rating = 2), countIf(predicted_rating = 3),
       countIf(predicted_rating = 4), countIf(predicted_rating = 5)],
      countIf(features['copy'] > 0), countIf(features['regenerate'] > 0 OR features['srv_regenerate'] > 0),
      countIf(features['abandon'] > 0), countIf(confidence >= {thr:Float32})
    FROM #{table(opts)} FINAL
    #{where}
    GROUP BY g ORDER BY g LIMIT 1000
    """

    worst = """
    SELECT conversation_id, avg(score) AS s, count() AS n FROM #{table(opts)} FINAL
    #{where} AND conversation_id != ''
    GROUP BY conversation_id ORDER BY s ASC, n DESC, conversation_id LIMIT 10
    """

    params = %{
      "env" => uuid_text(env_id),
      "from" => unix(from),
      "to" => unix(to),
      "thr" => Keyword.get(opts, :threshold, 0.7)
    }

    with {:ok, rows} <- raw(groups, params, opts),
         {:ok, worst} <- raw(worst, params, opts) do
      {:ok,
       %{
         groups: Enum.map(rows, &group_row(group, &1)),
         worst_conversations:
           for([c, s, n] <- worst, do: %{conversation_id: c, mean_score: round4(s), messages: n})
       }}
    end
  end

  defp group_column("alias"), do: "toString(alias_id)"
  defp group_column("model"), do: "toString(upstream_model)"
  defp group_column("day"), do: "toString(toDate(msg_ts))"
  defp group_column("stage"), do: "toString(stage)"
  defp group_column("model_version"), do: "toString(model_version)"
  defp group_column(_), do: "''"

  defp group_row(group, [key, n, s, labels, l, dist, copy, regen, abandon, confident]) do
    %{
      key: group_key(group, key),
      messages: n,
      mean_score: round4(s),
      labelled: labels,
      mean_label: if(labels > 0, do: round4(l)),
      predicted_ratings: dist,
      copy_rate: rate(copy, n),
      regenerate_rate: rate(regen, n),
      abandon_rate: rate(abandon, n),
      coverage: rate(confident, n)
    }
  end

  defp group_key("alias", u), do: id_of("mdl", u)
  defp group_key("none", _), do: nil
  defp group_key(_, k), do: k

  defp rate(_k, 0), do: 0.0
  defp rate(k, n), do: Float.round(k / n, 4)

  defp round4(x) when is_number(x), do: Float.round(x / 1, 4)
  defp round4(_), do: nil

  # --- plumbing -------------------------------------------------------------------------------------------------------

  defp query(sql, params, opts) do
    with {:ok, rows} <- raw(sql, params, opts), do: {:ok, Enum.map(rows, &row/1)}
  end

  defp row([
         env,
         prj,
         ts,
         msg,
         cnv,
         usr,
         mdl,
         um,
         mts,
         stage,
         ver,
         score,
         pr,
         pv,
         conf,
         top,
         f,
         er,
         l,
         lw,
         j,
         up
       ]) do
    %{
      env_id: env_id(env),
      project_id: id_of("prj", prj),
      ts: ts,
      message_id: msg,
      conversation_id: if(cnv == "", do: nil, else: cnv),
      user_id: id_of("usr", usr),
      alias_id: id_of("mdl", mdl),
      upstream_model: um,
      msg_ts: mts,
      stage: stage,
      model_version: ver,
      score: round4(score),
      predicted_rating: pr,
      predicted_value: if(pv == "", do: nil, else: pv),
      confidence: round4(conf),
      top_factors: Map.new(top, fn {k, v} -> {k, round4(v)} end),
      features: f,
      explicit_rating: er,
      label: l && round4(l),
      label_weight: lw,
      judge: j,
      updates: up
    }
  end

  defp raw(sql, params, opts) do
    case Ket.Analytics.query({sql, params}, conn: conn(opts, :read)) do
      {:ok, %{rows: rows}} -> {:ok, rows}
      {:error, _} -> {:error, Error.new(:unavailable, "analytics store unavailable")}
    end
  catch
    :exit, _ -> {:error, Error.new(:unavailable, "analytics store unavailable")}
  end

  defp env_id(text), do: id_of("env", text)

  defp id_of(_prefix, "00000000-0000-0000-0000-000000000000"), do: nil
  defp id_of(prefix, text), do: Ket.ID.encode(prefix, Ecto.UUID.dump!(text))

  defp uuid_text(id) do
    case Ket.ID.decode(id) do
      {:ok, {_, bin}} -> Ecto.UUID.load!(bin)
      :error -> "00000000-0000-0000-0000-000000000000"
    end
  end

  defp unix(nil), do: 0
  defp unix(%DateTime{} = t), do: DateTime.to_unix(t, :millisecond)
  defp unix(n) when is_integer(n), do: n

  defp table(opts), do: db(opts) <> "." <> @table

  defp cfg(opts, key),
    do: opts[key] || Keyword.get(Application.get_env(:ket, Ket.AI.Satisfaction, []), key)

  defp conn(opts, default), do: cfg(opts, :conn) || default

  # the KET_CH_URL database; tests pass `database`
  defp db(opts) do
    db =
      cfg(opts, :database) ||
        case Application.get_env(:ket, :boot, [])
             |> Keyword.get(:ch_url)
             |> then(&(&1 && URI.parse(&1).path)) do
          p when p in [nil, "", "/"] -> "ket"
          p -> String.trim_leading(p, "/")
        end

    if db =~ ~r/\A[A-Za-z_][A-Za-z0-9_]{0,63}\z/, do: db, else: "ket"
  end
end
