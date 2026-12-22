defmodule KetWeb.EventsTail do
  @moduledoc """
  Live tail over SSE (02 §15 `events.tail`, 08 §2.7): `GET /api/v1/environments/:env_id/events/tail
  [?event=<name>|event[]=a&event[]=b][&user=<distinct id | usr_ id>][&props=<JSON [[key, op, value], ...]>]
  [&stream=events|warnings|crashes]` with `authorization: Bearer <member token | ket_sk_…>`, or the dashboard's
  `ket_session` cookie (an `EventSource` cannot set headers; a GET, so no CSRF header).

      retry: 2000

      event: rows
      data: {"rows":[{"event":"checkout","ts":"…","uuid":"…","distinct_id":"…",…,"properties":{…}}],"dropped":0,"sampled_out":0,"seq":0}

      : ping

  - Authz is the `events.tail` Op (`events:read` through the member's roles, or an `sk` key of the env), run at connect
    and again on every heartbeat (25 s); a failed re-check sends `event: error` (`{"code","message"}`) and ends.
  - Rows come from `Ket.Ingest.Tail` (sampled at the edge); the filters run here, then at most `rate` (1,000) rows per
    second per connection are sent, batched every `flush_ms` (100 ms). Rows over the cap are counted in the next
    frame's `dropped`; `sampled_out` counts the env's events the edge left out of its sample.
  - Caps (`tail_limit`, 429) and slow-consumer disconnects are `Ket.Ingest.Tail`'s.

  Config `config :ket, #{inspect(__MODULE__)}`: `rate`, `flush_ms`, `heartbeat_ms`.
  """
  import Plug.Conn

  alias Ket.{Accounts, Error, Keys, Ops}
  alias Ket.Ingest.{Enrich, Tail}
  alias KetWeb.{OpsRouter, Problem}
  alias KetWeb.Plugs.ClientIP

  @defaults [rate: 1000, flush_ms: 100, heartbeat_ms: 25_000]
  @timers [:ket_tail_flush, :ket_tail_heartbeat]

  defp config(name),
    do: Keyword.get(Application.get_env(:ket, __MODULE__, []), name, @defaults[name])

  @doc "Serves the stream for `env_id` (see the moduledoc)."
  @spec call(Plug.Conn.t(), String.t(), String.t() | nil) :: Plug.Conn.t()
  def call(conn, env_id, request_id) do
    conn = fetch_query_params(conn)
    token = bearer(conn) || session(conn)

    ip =
      ClientIP.ip(conn)

    params =
      conn.query_params |> wrap("event") |> json_param("props") |> Map.put("env_id", env_id)

    with {:ok, actor} <- authorize(token, ip, request_id, env_id),
         {:ok, filter} <- run(conn, actor, params),
         :ok <- Tail.admit(filter.env_id, {actor.kind, actor.id}, filter.stream) do
      stream(conn, %{
        token: token,
        ip: ip,
        params: params,
        filter: filter,
        cap: max(div(rate(filter.stream) * config(:flush_ms), 1000), 1),
        # the message key of `Ket.Ingest.Tail`: the env for events, `{env, stream}` for the other streams
        key:
          if(filter.stream == "events",
            do: filter.env_id,
            else: {filter.env_id, filter.stream}
          ),
        buf: [],
        n: 0,
        dropped: 0,
        sampled_out: 0,
        seq: 0,
        timer: nil
      })
    else
      {:error, %Error{} = e} -> Problem.send(conn, e)
    end
  end

  # 03 §14.2: script invocations and logs are sampled to ≤ 200 rows/s per viewer
  defp rate(stream) when stream in ["invocations", "scripts"], do: min(config(:rate), 200)
  defp rate(_stream), do: config(:rate)

  defp wrap(q, key) do
    case q do
      %{^key => v} when is_binary(v) -> Map.put(q, key, [v])
      _ -> q
    end
  end

  # `props` travels as JSON text in the query; anything that does not parse is left for the Op to reject
  defp json_param(q, key) do
    with %{^key => v} when is_binary(v) <- q,
         {:ok, decoded} <- Jason.decode(v) do
      Map.put(q, key, decoded)
    else
      _ -> q
    end
  end

  @doc false
  # `authorization: Bearer <token>`, the scheme case-insensitive (RFC 9110 §11.1); nil when absent
  def bearer(conn) do
    with [h | _] <- get_req_header(conn, "authorization"),
         [scheme, t] <- String.split(h, " ", parts: 2),
         "bearer" <- String.downcase(scheme) do
      String.trim(t)
    else
      _ -> nil
    end
  end

  @doc false
  # the caller of a stream: a Bearer key (with the peer IP) or the dashboard session; KetWeb.ScratchStream too
  def actor(conn, request_id, env_id) do
    ip =
      ClientIP.ip(conn)

    authorize(bearer(conn) || session(conn), ip, request_id, env_id)
  end

  defp session(conn) do
    case KetWeb.Session.rest_actor(conn) do
      {:ok, _actor, token} -> {:session, token}
      _ -> nil
    end
  end

  defp authorize({:session, token}, _ip, request_id, env_id) do
    case Accounts.authenticate(token) do
      {:ok, session, _member} ->
        actor = KetWeb.Session.in_org(Accounts.actor(session, nil), %{"env_id" => env_id})

        # enforced SSO and required 2FA of the env's org (08 §9.3)
        with :ok <- Accounts.gate(session, actor.org_id),
             do: {:ok, %{actor | request_id: request_id}}

      :error ->
        {:error, Error.new(:unauthenticated, "the session ended")}
    end
  end

  # the app API surface (R-19 `rest`) and the key's IP allowlist
  defp authorize(token, ip, request_id, _env_id) do
    case Keys.authenticate(token, "rest", ip) do
      {:ok, actor} -> {:ok, %{actor | request_id: request_id}}
      :error -> {:error, Error.new(:unauthenticated, "missing or invalid token")}
    end
  end

  defp run(conn, actor, params),
    do: Ops.run("events.tail", actor, params, OpsRouter.audit_opts(conn))

  # the heartbeat re-check: the token still authenticates and still grants the tail
  defp recheck(conn, token, ip, params) do
    with {:ok, actor} <- authorize(token, ip, nil, params["env_id"]), do: run(conn, actor, params)
  end

  defp stream(conn, st) do
    conn =
      conn
      |> put_resp_content_type("text/event-stream")
      |> put_resp_header("cache-control", "no-cache")
      |> send_chunked(200)

    timer(:ket_tail_heartbeat, config(:heartbeat_ms))

    conn =
      case chunk(conn, "retry: 2000\n\n") do
        {:ok, conn} -> loop(conn, st)
        {:error, _} -> conn
      end

    Tail.release()
    drain()
    conn
  end

  defp loop(conn, st) do
    receive do
      {:ket_tail, key, rows, skipped} when key == st.key ->
        loop(conn, add(st, rows, skipped))

      :ket_tail_flush ->
        frame = %{
          rows: st.buf |> Enum.reverse() |> Enum.map(&json_row/1),
          dropped: st.dropped,
          sampled_out: st.sampled_out,
          seq: st.seq
        }

        st = %{st | buf: [], n: 0, dropped: 0, sampled_out: 0, seq: st.seq + 1, timer: nil}
        send_or_stop(conn, st, ["event: rows\ndata: ", Jason.encode!(frame), "\n\n"], false)

      :ket_tail_heartbeat ->
        timer(:ket_tail_heartbeat, config(:heartbeat_ms))

        case recheck(conn, st.token, st.ip, st.params) do
          {:ok, _} ->
            send_or_stop(conn, st, ": ping\n\n", false)

          {:error, e} ->
            err = Jason.encode!(%{code: e.code, message: e.message})
            send_or_stop(conn, st, ["event: error\ndata: ", err, "\n\n"], true)
        end

      # Bandit's own messages (HTTP/2 window updates, `:plug_conn` notices) stay for Bandit's selective receives
      other
      when not (is_tuple(other) and tuple_size(other) == 2 and
                    elem(other, 0) in [:bandit, :plug_conn]) ->
        loop(conn, st)
    end
  end

  defp send_or_stop(conn, st, data, stop?) do
    case chunk(conn, data) do
      {:ok, conn} when not stop? -> loop(conn, st)
      {:ok, conn} -> conn
      {:error, _} -> conn
    end
  end

  # the filters, then the per-connection cap: `cap` rows per flush window
  defp add(st, rows, skipped) do
    matched = Enum.filter(rows, &keep?(st.filter, &1))
    taken = Enum.take(matched, st.cap - st.n)
    k = length(taken)

    st = %{
      st
      | buf: Enum.reverse(taken, st.buf),
        n: st.n + k,
        dropped: st.dropped + length(matched) - k,
        sampled_out: st.sampled_out + skipped
    }

    if st.timer == nil and (st.n > 0 or st.dropped > 0 or st.sampled_out > 0),
      do: %{st | timer: timer(:ket_tail_flush, config(:flush_ms))},
      else: st
  end

  defp keep?(filter, row) do
    (filter.event == nil or row[:event] in filter.event) and
      (filter.user == nil or filter.user in user_ids(row)) and
      Enum.all?(filter.props, &prop?(&1, row))
  end

  defp user_ids(row),
    do: [row[:distinct_id], row[:anonymous_id], row[:app_user_id], row[:user_id]]

  # 08 §2.7 props filters: a promoted `$` key reads the row's columns, any other key its properties
  defp prop?({key, op, want}, row) do
    have =
      case Map.fetch(promoted(), key) do
        {:ok, col} -> get_in(row, [:columns, col])
        :error -> property(row, key)
      end

    compare(op, have, want)
  end

  # the enrichment columns are addressable by their `$` name too
  @geo %{
    "$country_code" => :country_code,
    "$region" => :region,
    "$city" => :city,
    "$referring_domain" => :referring_domain
  }
  defp promoted, do: Map.merge(Enrich.promoted(), @geo)

  defp property(%{properties: text}, key) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, %{} = props} ->
        case Map.fetch(props, key) do
          {:ok, v} -> v
          :error -> get_path(props, String.split(key, "."))
        end

      _ ->
        nil
    end
  end

  defp property(_row, _key), do: nil

  defp get_path(v, []), do: v
  defp get_path(%{} = m, [k | rest]), do: get_path(Map.get(m, k), rest)
  defp get_path(_, _), do: nil

  defp compare("is_set", have, _), do: have != nil
  defp compare("is_not_set", have, _), do: have == nil
  defp compare(_op, nil, _want), do: false
  defp compare("eq", have, want), do: same?(have, want)
  defp compare("neq", have, want), do: not same?(have, want)

  defp compare("contains", have, want)
       when is_binary(have) and (is_binary(want) or is_number(want) or is_boolean(want)),
       do: String.contains?(String.downcase(have), String.downcase(to_string(want)))

  defp compare(op, have, want) when is_number(have) and is_number(want) do
    case op do
      "gt" -> have > want
      "gte" -> have >= want
      "lt" -> have < want
      "lte" -> have <= want
      _ -> false
    end
  end

  defp compare(_op, _have, _want), do: false

  # a filter value typed in a query string compares to a number or boolean by its text
  defp same?(have, want) when is_binary(want) and not is_binary(have),
    do: Jason.encode!(have) == want

  defp same?(have, want), do: have == want

  defp json_row(row) do
    Enum.reduce([:properties, :set, :set_once], row, fn k, row ->
      case row do
        %{^k => text} when is_binary(text) -> %{row | k => Jason.Fragment.new(text)}
        _ -> row
      end
    end)
  end

  # the refs stay in the process dictionary so the stream can cancel them before its process serves another request
  defp timer(msg, ms) do
    ref = Process.send_after(self(), msg, ms)
    Process.put(msg, ref)
    ref
  end

  # keep-alive: the next request on this process must not see this stream's timers or rows
  defp drain do
    for msg <- @timers, ref = Process.delete(msg), do: Process.cancel_timer(ref)
    flush_mailbox()
  end

  defp flush_mailbox do
    receive do
      {:ket_tail, _, _, _} -> flush_mailbox()
      msg when msg in @timers -> flush_mailbox()
    after
      0 -> :ok
    end
  end
end
