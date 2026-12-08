defmodule Ket.AI.Observe.Writer do
  @moduledoc """
  The ClickHouse writer of `ai_requests` rows and `ai_bodies` (04 §12.2, `Ket.AI.Observe.BodyWriter` of the plan),
  one per `ai` node (`config :ket, Ket.AI.Observe, writer: false` leaves it out, as in tests that start their own).

  Rows arrive by cast (`push/2`) and are written every `flush_ms` (1 s) or at `max_rows` (5,000). A flush:

    1. looks up, per env, which users of the `full` rows opted out (user properties `$ai_logging_opt_out` or
       `$is_child` = true, 04 §12.1, 06 §5.11); their bodies are dropped and the row says `metadata` / `opt_out`.
       A failed lookup drops the bodies too (fail closed);
    2. prepares the bodies on up to 4 tasks: media placeholders, redaction (`Ket.AI.Redact`, one state per
       request/response pair), zstd level 3; a side over 64 KB compressed goes to `Ket.Storage`
       (`org/prj/env/ai-bodies/yyyy/mm/air_…-req.zst`) and the row keeps its key;
    3. encodes each row on its own (`Ket.Analytics.encode/2`): a row that does not encode (a field of the wrong type) is dropped and
       logged with its column, telemetry `[:ket, :ai, :observe, :dropped]` reason `:invalid_row`, so one bad row
       never costs the batch;
    4. inserts both tables. A failed insert keeps its rows for the next flush (at most `max_buffer`, 100,000, per
       table, oldest dropped).

  Pushes while the mailbox holds more than `max_queue` (10,000) messages are dropped, bodies first (more than a
  tenth): telemetry `[:ket, :ai, :observe, :dropped]` (`%{rows}`, `%{table, reason}`); the body drop is the
  plan's `ket_ai_body_dropped_total`. `[:ket, :ai, :observe, :flush]` (`%{rows}`, `%{table, result}`).

  Options (child spec or `config :ket, Ket.AI.Observe`): `conn` (insert pool, default `:write`),
  `read_conn` (opt-out lookups, default `:read`), `flush_ms`, `max_rows`, `max_buffer`, `max_queue`.
  """
  use GenServer
  require Logger

  alias Ket.AI.Redact
  alias Ket.Analytics.Error, as: AnalyticsError
  alias Ket.Analytics.Freeze
  alias Ket.Otel.Export

  @zero <<0::128>>
  @inline_max 65_536
  @opt_out_keys ["$ai_logging_opt_out", "$is_child"]

  @req_columns ~w(env_id ts uuid conversation_id message_id user_id app_user_id client_id virtual_key_id provider
    provider_connection_id requested_model model_alias resolved_model route_reason status http_status error_code
    stream input_tokens output_tokens cache_read_tokens cache_write_tokens reasoning_tokens cost_micros latency_ms
    ttft_ms upstream_ms body_key properties received_at retention_days key_id key_kind alias_id api_type
    ingress_format egress_format translated attempts abort_action finish_reason ket_overhead_us
    tokens_cache_write_5m tokens_cache_write_1h usage_estimated upstream_cost_micros client trace_id log_level
    log_level_source model_kind units_audio_s_in units_audio_s_out app insured provider_cost_micros origin purpose
    error_message conv_source cache_savings_micros span_id script_version invocation_id)
  @req_types [
    "UUID",
    "DateTime64(3, 'UTC')",
    "UUID",
    "String",
    "String",
    "UUID",
    "String",
    "UUID",
    "UUID",
    "LowCardinality(String)",
    "UUID",
    "LowCardinality(String)",
    "LowCardinality(String)",
    "LowCardinality(String)",
    "LowCardinality(String)",
    "LowCardinality(String)",
    "UInt16",
    "LowCardinality(String)",
    "UInt8",
    "UInt32",
    "UInt32",
    "UInt32",
    "UInt32",
    "UInt32",
    "Int64",
    "UInt32",
    "UInt32",
    "UInt32",
    "String",
    "String",
    "DateTime64(3, 'UTC')",
    "UInt16",
    "UUID",
    "LowCardinality(String)",
    "UUID",
    "LowCardinality(String)",
    "LowCardinality(String)",
    "LowCardinality(String)",
    "UInt8",
    "UInt8",
    "LowCardinality(String)",
    "LowCardinality(String)",
    "UInt32",
    "UInt32",
    "UInt32",
    "UInt8",
    "Nullable(UInt64)",
    "LowCardinality(String)",
    "String",
    "LowCardinality(String)",
    "LowCardinality(String)",
    "LowCardinality(String)",
    "Float32",
    "Float32",
    "LowCardinality(String)",
    "UInt8",
    "Int64",
    "LowCardinality(String)",
    "LowCardinality(String)",
    "String",
    "LowCardinality(String)",
    "Int64",
    "String",
    "UUID",
    "UUID"
  ]
  @body_columns ~w(env_id ts request_id user_id request response request_ref response_ref response_kind redactions
    body_retention_days)
  @body_types [
    "UUID",
    "DateTime64(3, 'UTC')",
    "UUID",
    "UUID",
    "String",
    "String",
    "String",
    "String",
    "LowCardinality(String)",
    "Map(LowCardinality(String), UInt16)",
    "UInt16"
  ]

  @defaults [flush_ms: 1_000, max_rows: 5_000, max_buffer: 100_000, max_queue: 10_000]

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def child_spec(opts),
    do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, shutdown: 15_000}

  @doc "Whether the writer runs on this node."
  @spec running?() :: boolean()
  def running?, do: Process.whereis(__MODULE__) != nil

  @doc "Queues a request row and its bodies (or nil). Drops them when overloaded."
  @spec push(map(), map() | nil) :: :ok
  def push(row, bodies) do
    pid = Process.whereis(__MODULE__)
    max = config([], :max_queue)

    case pid && Process.info(pid, :message_queue_len) do
      {:message_queue_len, n} when n > max ->
        dropped(1, "ai_requests", :overload)
        if bodies, do: dropped(1, "ai_bodies", :overload)

      {:message_queue_len, n} ->
        bodies =
          if bodies && n > div(max, 10) do
            dropped(1, "ai_bodies", :overload)
            nil
          else
            bodies
          end

        GenServer.cast(pid, {:push, row, bodies})

      _ ->
        :ok
    end

    :ok
  end

  @doc "Writes everything queued now. For tests and shutdown."
  @spec flush() :: :ok | {:error, term()}
  def flush, do: GenServer.call(__MODULE__, :flush, 60_000)

  # --- server ---------------------------------------------------------------------------------------------------

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    st = %{opts: opts, pending: [], n: 0, reqs: [], bodies: [], retry: false}
    schedule(st)
    {:ok, st}
  end

  @impl true
  def handle_cast({:push, row, bodies}, st) do
    st = %{st | pending: [{row, bodies} | st.pending], n: st.n + 1}
    full? = st.n >= config(st.opts, :max_rows) and not st.retry
    {:noreply, if(full?, do: write(st), else: st)}
  end

  @impl true
  def handle_call(:flush, _from, st) do
    st = write(st)
    {:reply, if(st.reqs == [] and st.bodies == [], do: :ok, else: {:error, :insert_failed}), st}
  end

  @impl true
  def handle_info(:flush, st) do
    schedule(st)
    {:noreply, write(st)}
  end

  def handle_info(_msg, st), do: {:noreply, st}

  @impl true
  def terminate(_reason, st), do: write(st)

  defp schedule(st), do: Process.send_after(self(), :flush, config(st.opts, :flush_ms))

  defp config(opts, name) do
    Keyword.get(opts, name) ||
      Keyword.get(Application.get_env(:ket, Ket.AI.Observe, []), name, @defaults[name])
  end

  defp conn(opts, name, default),
    do:
      Keyword.get(opts, name) ||
        Keyword.get(Application.get_env(:ket, Ket.AI.Observe, []), name, default)

  # --- flush ----------------------------------------------------------------------------------------------------

  defp write(st) do
    items = Enum.reverse(st.pending)
    items = opt_out(items, conn(st.opts, :read_conn, :read))

    prepared =
      items
      |> Task.async_stream(&prepare/1,
        max_concurrency: 4,
        timeout: 60_000,
        on_timeout: :kill_task
      )
      |> Enum.zip(items)
      |> Enum.map(fn
        {{:ok, done}, _} -> done
        # a body that could not be prepared in time is not stored; the row still is
        {_, {row, _}} -> {row, nil}
      end)

    # after opt-out and redaction: only what Ket stores may leave it (12 §6.3); bodies kept out of line are not sent
    for {row, body} <- prepared,
        do: Export.ai(row, body && %{request: body.request, response: body.response})

    reqs =
      Enum.reduce(prepared, st.reqs, fn {row, _}, acc ->
        encoded(acc, "ai_requests", row[:request_id], @req_columns, @req_types, fn ->
          encode_req(row)
        end)
      end)

    bodies =
      Enum.reduce(prepared, st.bodies, fn
        {_, nil}, acc ->
          acc

        {_, b}, acc ->
          encoded(acc, "ai_bodies", b[:request_id], @body_columns, @body_types, fn ->
            encode_body(b)
          end)
      end)

    {reqs, nr} = insert(st, "ai_requests", @req_columns, reqs)
    {bodies, nb} = insert(st, "ai_bodies", @body_columns, bodies)
    %{st | pending: [], n: 0, reqs: reqs, bodies: bodies, retry: nr + nb > 0}
  end

  defp insert(_st, _table, _cols, []), do: {[], 0}

  # rows are encoded already already (`encoded/6`)
  defp insert(st, table, cols, rows) do
    data = Enum.reverse(rows)

    settings =
      if table == "ai_requests", do: [input_format_binary_read_json_as_string: 1], else: []

    result =
      Ket.Analytics.insert_encoded(table, data,
        columns: cols,
        conn: conn(st.opts, :conn, :write),
        settings: settings,
        token: Ket.Analytics.content_token(table, data)
      )

    n = length(rows)

    :telemetry.execute([:ket, :ai, :observe, :flush], %{rows: n}, %{
      table: table,
      result: if(result == :ok, do: :ok, else: :error)
    })

    if result == :ok do
      {[], 0}
    else
      Logger.warning(
        "#{n} #{table} rows not written: #{inspect(elem(result, 1)) |> binary_slice(0, 200)}"
      )

      {max, drop} = buffer_limit(st, result)
      if n > max, do: drop.(n - max, table)
      kept = Enum.take(rows, max)
      {kept, length(kept)}
    end
  end

  # `acc` with the row of `fun` (its values) encoded, or without it when a value does not fit its column type
  defp encoded(acc, table, id, cols, types, fun) do
    [Ket.Analytics.encode([fun.()], types) | acc]
  rescue
    e ->
      Logger.error(
        "#{table} row #{inspect(id)} dropped: #{bad_column(fun, cols, types)} does not encode " <>
          "(#{e.__struct__ |> inspect()})"
      )

      dropped(1, table, :invalid_row)
      acc
  end

  # the first column whose value does not encode, named with the value's kind (an atom by value): never data
  defp bad_column(fun, cols, types) do
    [cols, types, fun.()]
    |> Enum.zip()
    |> Enum.find_value("a field", fn {col, type, v} ->
      if encodes?(v, type), do: nil, else: "column #{col} (#{type}) = #{kind(v)}"
    end)
  rescue
    _ -> "a field"
  end

  defp encodes?(v, type) do
    _ = Ket.Analytics.encode([[v]], [type])
    true
  rescue
    _ -> false
  end

  defp kind(v) when is_atom(v), do: inspect(v)
  defp kind(v) when is_binary(v), do: "a string"
  defp kind(v) when is_integer(v), do: "an integer"
  defp kind(v) when is_float(v), do: "a float"
  defp kind(v) when is_map(v), do: "a map"
  defp kind(v) when is_list(v), do: "a list"
  defp kind(_v), do: "a term"
  # while analytics writes are frozen (11 §10.5) at most `Freeze.frozen_buffer/0` rows stay
  defp buffer_limit(st, {:error, %AnalyticsError{kind: :frozen}}),
    do: {min(config(st.opts, :max_buffer), Freeze.frozen_buffer()), &Freeze.dropped/2}

  defp buffer_limit(st, _result),
    do: {config(st.opts, :max_buffer), &dropped(&1, &2, :buffer_full)}

  defp dropped(n, table, reason),
    do:
      :telemetry.execute([:ket, :ai, :observe, :dropped], %{rows: n}, %{
        table: table,
        reason: reason
      })

  # --- opt-out --------------------------------------------------------------------------------------------------

  defp opt_out(items, read_conn) do
    asked =
      for {%{user_id: u, env_id: e}, b} <- items, b != nil, u != nil, uniq: true, do: {e, u}

    if asked == [] do
      items
    else
      out =
        asked
        |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
        |> Enum.flat_map(fn {env, users} -> opted_out(read_conn, env, users) end)
        |> MapSet.new()

      Enum.map(items, &drop_opted_out(&1, out))
    end
  end

  defp drop_opted_out({%{user_id: u, env_id: e} = row, b} = item, out)
       when b != nil and u != nil do
    if MapSet.member?(out, {e, u}),
      do: {%{row | log_level: "metadata", log_level_source: "opt_out"}, nil},
      else: item
  end

  defp drop_opted_out(item, _out), do: item

  # `[{env, user}]` who opted out; every asked user when the lookup fails (fail closed)
  defp opted_out(conn, env_id, users) do
    sql = """
    SELECT DISTINCT toString(user_id) FROM user_properties FINAL
    WHERE env_id = {env:UUID} AND user_id IN {users:Array(UUID)} AND key IN {keys:Array(String)}
      AND value = 'true' AND is_deleted = 0
    """

    params = %{
      "env" => Ecto.UUID.cast!(uuid(env_id, "env")),
      "users" => Enum.map(users, &Ecto.UUID.cast!(uuid(&1, "usr"))),
      "keys" => @opt_out_keys
    }

    case Ket.Analytics.query({sql, params}, conn: conn) do
      {:ok, %{rows: rows}} ->
        for [u] <- rows,
            {:ok, bin} <- [Ecto.UUID.dump(u)],
            do: {env_id, Ket.ID.encode("usr", bin)}

      {:error, e} ->
        Logger.warning(
          "AI logging opt-out lookup failed, bodies not stored: #{Exception.message(e)}"
        )

        for u <- users, do: {env_id, u}
    end
  catch
    :exit, _ -> for u <- users, do: {env_id, u}
  end

  # --- bodies ---------------------------------------------------------------------------------------------------

  defp prepare({row, nil}), do: {row, nil}

  defp prepare({row, b}) do
    st = Redact.new(b.redact)
    {req, st} = redact_json(b.request, st)

    {resp, st} =
      case {b.response, b.kind} do
        {nil, _} -> {"", st}
        {bin, :sse} -> Redact.sse(bin, st, fn t, st -> t |> Redact.media() |> Redact.json(st) end)
        {bin, _} -> redact_json(bin, st)
      end

    with {:ok, req_inline, req_ref} <- side(row, b, req, "req"),
         {:ok, resp_inline, resp_ref} <- side(row, b, resp, "resp") do
      body = %{
        env_id: row.env_id,
        ts: row.ts,
        request_id: row.request_id,
        user_id: row.user_id,
        request: req_inline,
        response: resp_inline,
        request_ref: req_ref,
        response_ref: resp_ref,
        response_kind: if(b.kind == :sse, do: "sse", else: "json"),
        redactions: Redact.summary(st),
        body_retention_days: b.retention_days
      }

      {%{row | body_key: "ch"}, body}
    else
      _ -> {row, nil}
    end
  end

  defp redact_json(bin, st) do
    case decode(bin) do
      {:ok, term} ->
        {t, st} = term |> Redact.media() |> Redact.json(st)
        {IO.iodata_to_binary(:json.encode(t)), st}

      :error ->
        Redact.string(bin, st)
    end
  end

  defp decode(bin) do
    {:ok, :json.decode(bin)}
  rescue
    _ -> :error
  end

  # `{:ok, inline, ref}`: small sides stay in the row, larger ones go to object storage
  defp side(_row, _b, "", _tag), do: {:ok, "", ""}

  defp side(row, b, bin, tag) do
    z = IO.iodata_to_binary(:zstd.compress(bin, %{compressionLevel: 3}))

    cond do
      byte_size(z) <= @inline_max ->
        {:ok, z, ""}

      b.org_id == nil or b.project_id == nil ->
        :error

      true ->
        key =
          Ket.Storage.key(
            %{org_id: b.org_id, project_id: b.project_id, env_id: row.env_id},
            "ai-bodies",
            "#{row.request_id}-#{tag}",
            "zst",
            row.ts
          )

        case Ket.Storage.put(key, z) do
          {:ok, _} ->
            {:ok, "", key}

          error ->
            dropped(1, "ai-bodies", :storage)
            Logger.warning("AI body #{row.request_id} not stored: #{inspect(error)}")
            :error
        end
    end
  end

  # --- encoding -------------------------------------------------------------------------------------------------

  defp encode_req(r) do
    [
      uuid(r.env_id, "env"),
      r.ts,
      uuid(r.request_id, "air"),
      binary_slice(r.conversation_id, 0, 256),
      binary_slice(r.message_id, 0, 64),
      uuid(r.user_id, "usr"),
      binary_slice(r.app_user_id, 0, 200),
      @zero,
      if(r.key_kind == "vk", do: uuid(r.key_id, "key"), else: @zero),
      r.provider_slug,
      uuid(r.provider_id, "prv"),
      binary_slice(r.model, 0, 256),
      r.alias,
      r.upstream_model,
      r.route_reason,
      r.status,
      min(r.http_status, 65_535),
      r.error,
      if(r.stream, do: 1, else: 0),
      u32(r.input),
      u32(r.output),
      u32(r.cache_read),
      u32(r.cache_write_5m + r.cache_write_1h),
      u32(r.reasoning),
      r.cost_micros,
      u32(r.latency_ms),
      u32(r.ttft_ms),
      u32(r.upstream_ms),
      r.body_key,
      IO.iodata_to_binary(:json.encode(r.properties)),
      r.ts,
      min(r.retention_days, 65_535),
      uuid(r.key_id, "key"),
      r.key_kind,
      uuid(r.alias_id, "mdl"),
      r.api_type,
      r.ingress_format,
      r.egress_format,
      if(r.translated, do: 1, else: 0),
      min(r.attempts, 255),
      r.abort_action,
      r.finish_reason,
      u32(r.overhead_us),
      u32(r.cache_write_5m),
      u32(r.cache_write_1h),
      if(r.usage_estimated, do: 1, else: 0),
      r.upstream_cost_micros,
      binary_slice(r.client, 0, 64),
      binary_slice(r.trace_id, 0, 128),
      r.log_level,
      r.log_level_source,
      Map.get(r, :model_kind, "chat"),
      Map.get(r, :audio_s_in, 0.0),
      Map.get(r, :audio_s_out, 0.0),
      binary_slice(Map.get(r, :app, ""), 0, 128),
      if(Map.get(r, :insured, false), do: 1, else: 0),
      Map.get(r, :provider_cost_micros) || r.cost_micros,
      Map.get(r, :origin, "app"),
      Map.get(r, :purpose, ""),
      Map.get(r, :error_message, ""),
      Map.get(r, :conv_source, ""),
      Map.get(r, :cache_savings_micros, 0),
      binary_slice(Map.get(r, :span_id, ""), 0, 16),
      uuid(Map.get(r, :script_version), "scv"),
      uuid(Map.get(r, :invocation_id), "inv")
    ]
  end

  defp encode_body(b) do
    [
      uuid(b.env_id, "env"),
      b.ts,
      uuid(b.request_id, "air"),
      uuid(b.user_id, "usr"),
      b.request,
      b.response,
      b.request_ref,
      b.response_ref,
      b.response_kind,
      Map.new(b.redactions, fn {k, v} -> {k, min(v, 65_535)} end),
      min(b.body_retention_days, 65_535)
    ]
  end

  defp u32(n) when is_integer(n), do: n |> max(0) |> min(4_294_967_295)
  defp u32(_), do: 0

  # ids that are not of the expected type are stored as the zero UUID
  defp uuid(nil, _prefix), do: @zero

  defp uuid(id, prefix) do
    case Ket.ID.decode(id, prefix) do
      {:ok, bin} -> bin
      :error -> @zero
    end
  end
end
