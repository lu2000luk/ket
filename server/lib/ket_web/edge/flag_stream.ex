defmodule KetWeb.Edge.FlagStream do
  @moduledoc """
  Flag streams (05 §6.4) over SSE, one process per connection; `Ket.Flags.StreamHub` admits them under its caps
  (`503 unavailable`, Retry-After 60, per env and per client address and pk key) and tells them of snapshot changes.

  - `GET /f/v1/stream` (`authorization: Bearer ket_sk_…`): server SDKs. `retry: 2000`, then a `put` of the §4.3
    payload (`id` = its version) or, when `Last-Event-ID` (or `?since=`) is a version the node's patch ring reaches
    back to, the `patch` events after it (none when it is current). Each change is one pre-encoded `patch`, or a new
    `put` when the ring cannot bridge it. `event: ping` (`{"t": epoch ms}`) every 25 s.
  - `POST /f/v1/stream` (`ket_pk_…` with an optional `ket-user-token`, or `ket_sk_…`), body `{"context": {…}}`
    (≤ #{4_096} bytes): client SDKs. `values` (`{version, flags: {key: Ket.Flags.Eval.Result.json/1}}`, the
    `POST /f/v1/evaluate` result) first, then `changed`
    with only the flags whose value, variant, reason or version changed for this context, and each flag gone for it
    as `{"value": null, "reason": "ERROR", "errorCode": "FLAG_NOT_FOUND"}`. As for `POST /f/v1/evaluate` (§6.2): a
    pk sees `client_visible` flags only (an sk too with `"client_only": true`), and the identity rule and context
    filling are `Ket.Flags.Snapshot.evaluate_all/3`'s (an sk is trusted), with the edge's `request` and `geo` facts
    taken at connect. A verified stream follows its user's `uflag:<env_id>:<usr_id>` topic (`$flags.` overrides,
    `$offer.` writes, 05 §8) and re-evaluates on it. `exposures` in the body is accepted and ignored (streams record
    none). With `"include": ["messages"]` the stream also carries in-app message eligibility (05 §11.6): after
    `values`, one `message` event (`Ket.Messaging.InApp.wire/4` plus `"eligible": true`) per eligible message, and on
    later changes (the env's messages, the user's `$iam.`/`$inbox` keys, flags) a `message` event for each message
    that became eligible or changed (`version`) and `{"id", "eligible": false}` for each that no longer is.
    `ping` as above.
  - Each connect takes one token of the flag bucket (`KetWeb.Edge.Flags.rate/3`), as an evaluation does.
  - Both open with a 2 KB padding comment (for proxies that buffer `text/event-stream`). Each heartbeat checks the
    key again, and the user token when it verified at connect; a failure sends `event: error` (`{"code","message"}`,
    `token_expired` for the token) and ends the stream.

  Shortcut: a client stream re-evaluates all its flags on each change; evaluate only the changed keys when a node
  holds enough client streams for it to matter.
  """
  import Plug.Conn

  alias Ket.{Error, ID, Keys, UserKV}
  alias Ket.Flags.Eval.Result
  alias Ket.Flags.{Snapshot, StreamHub}
  alias Ket.Messaging.InApp
  alias Ket.Scripts.FlagHook
  alias KetWeb.Edge.{ComputedSubscriptions, Flags}
  alias KetWeb.Plugs.ClientIP
  alias KetWeb.Problem

  @max_body 4_096
  @gone %{"value" => nil, "reason" => "ERROR", "errorCode" => "FLAG_NOT_FOUND"}
  @padding ":" <> String.duplicate(" ", 2048) <> "\n\n"

  @doc "Serves `GET /f/v1/stream`."
  def server(conn) do
    case authenticate(conn) do
      {:ok, %{kind: :sk} = a} -> stream(conn, %{auth: a, last: since(conn), client: nil})
      {:ok, _} -> Problem.send(conn, Error.new(:forbidden, "this stream needs a ket_sk_ key"))
      {:error, e} -> Problem.send(conn, e)
    end
  end

  @doc "Serves `POST /f/v1/stream`."
  def client(conn) do
    with {:ok, a} <- authenticate(conn),
         {:ok, %{"context" => ctx} = body, conn} <- context(conn) do
      app = get_in(ctx, ["user", "appId"])
      verified = a.kind == :sk or (is_binary(app) and Keys.verified?(a, a.user_token, app))
      client_only = a.kind == :pk or body["client_only"] == true
      user = if is_map(ctx["user"]), do: ctx["user"], else: %{}

      client = %{
        ctx: ctx,
        app: app,
        verified: verified,
        client_only: client_only,
        values: %{},
        request: Flags.facts(conn),
        usr: if(verified, do: usr(a, user)),
        # in-app messages (05 §11.6): nil when not asked, else the served `{id => version}`
        messages: if("messages" in List.wrap(body["include"]), do: %{})
      }

      stream(conn, %{auth: a, last: nil, client: client})
    else
      {:error, e} -> Problem.send(conn, e)
      {:error, e, conn} -> Problem.send(conn, e)
    end
  end

  defp authenticate(conn) do
    ip = ClientIP.ip(conn)

    with "Bearer " <> token <- header(conn, "authorization"),
         {:ok, key} <- Keys.authenticate_public(token, ip) do
      {:ok, Map.merge(key, %{token: token, ip: ip, user_token: header(conn, "ket-user-token")})}
    else
      _ -> {:error, Error.new(:unauthenticated, "a ket_pk_ or ket_sk_ key is required")}
    end
  end

  # the user Snapshot.evaluate_all/3 fills for this context (a trusted caller may name its own `user.id`)
  defp usr(%{kind: kind, env_id: env}, user) do
    case {kind, user["id"], user["appId"], user["anonymousId"]} do
      {:sk, id, _, _} when is_binary(id) and id != "" -> id
      {_, _, app, _} when is_binary(app) and app != "" -> ID.derive_user(env, :app_user, app)
      {_, _, _, anon} when is_binary(anon) and anon != "" -> ID.derive_user(env, :anonymous, anon)
      _ -> nil
    end
  end

  defp since(conn) do
    v = header(conn, "last-event-id") || fetch_query_params(conn).query_params["since"]

    case is_binary(v) && Integer.parse(v) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp context(conn) do
    case read_body(conn, length: @max_body) do
      {:ok, body, conn} ->
        case Jason.decode(body) do
          {:ok, %{"context" => %{} = ctx} = body}
          when not is_map_key(ctx, "user") or is_map(:erlang.map_get("user", ctx)) ->
            {:ok, body, conn}

          _ ->
            {:error, Error.new(:invalid_input, ~s(the body must be {"context": {…}})), conn}
        end

      {:more, _, conn} ->
        {:error, Error.new(:payload_too_large, "the context is larger than #{@max_body} bytes"),
         put_resp_header(conn, "connection", "close")}

      {:error, _} ->
        {:error, Error.new(:request_timeout, "the request body timed out")}
    end
  end

  # rate token, then a warm snapshot (a cold env builds here, never inside the StreamHub call), then admission
  defp stream(conn, s) do
    with :ok <- Flags.rate(conn, s.auth, :flags),
         {:ok, _} <- Snapshot.payload(s.auth.env_id),
         :ok <- StreamHub.admit(s.auth.env_id, ip_key(conn, s.auth)) do
      follow(s)
      follow_messages(s)

      case update(s) do
        {:ok, s, events} ->
          open(conn, s, events)

        {:error, e} ->
          cleanup()
          Problem.send(conn, e)
      end
    else
      {:error, e} -> Problem.send(conn, e)
    end
  end

  # subscribed before the first read, so no change after it is missed
  defp follow(%{auth: a, client: %{usr: usr}}) when is_binary(usr) do
    topic = UserKV.flag_topic(a.env_id, usr)
    :ok = Phoenix.PubSub.subscribe(Ket.PubSub, topic)
    Process.put(:ket_flag_uflag, topic)
  end

  defp follow(_s), do: :ok

  defp follow_messages(%{auth: a, client: %{messages: %{}}}) do
    topic = InApp.topic(a.env_id)
    :ok = Phoenix.PubSub.subscribe(Ket.PubSub, topic)
    Process.put(:ket_flag_iam, topic)
  end

  defp follow_messages(_s), do: :ok

  defp open(conn, s, events) do
    conn =
      conn
      |> put_resp_content_type("text/event-stream")
      |> put_resp_header("cache-control", "no-cache")
      |> send_chunked(200)

    heartbeat()

    conn =
      case chunk(conn, ["retry: 2000\n\n", @padding | events]) do
        {:ok, conn} -> loop(conn, s)
        {:error, _} -> conn
      end

    cleanup()
    conn
  end

  defp ip_key(conn, %{kind: :pk, key_id: key_id}),
    do: {key_id, ComputedSubscriptions.prefix(ClientIP.ip(conn))}

  defp ip_key(_conn, _auth), do: nil

  # server stream: the ring's patches when they start at `last`, else a put (none when `last` is current)
  defp update(%{client: nil, last: last} = s) do
    case StreamHub.patches(s.auth.env_id, last) do
      [{_, ^last, _} | _] = ps ->
        {:ok, %{s | last: ps |> List.last() |> elem(0)}, Enum.map(ps, &elem(&1, 2))}

      _ ->
        with {:ok, snap} <- Snapshot.payload(s.auth.env_id) do
          put(s, snap)
        end
    end
  end

  # client stream: the flags whose value, variant, reason or version changed; a flag gone for this context (deleted,
  # archived, no longer client visible) is sent as FLAG_NOT_FOUND so the SDK falls back to the caller's default
  defp update(%{client: c} = s) do
    opts = [
      client_only: c.client_only,
      trusted: s.auth.kind == :sk,
      user_token: s.auth.user_token,
      request: c.request,
      hook: FlagHook.fun(s.auth.env_id)
    ]

    with {:ok, version, results} <- Snapshot.evaluate_all(s.auth.env_id, c.ctx, opts) do
      values = Map.new(results, fn {k, r} -> {k, Result.json(r)} end)
      gone = for k <- Map.keys(c.values), not Map.has_key?(values, k), into: %{}, do: {k, @gone}
      cmp = &Map.take(&1, ~w(value variant reason fv))

      changed =
        values
        |> Map.filter(fn {k, v} -> cmp.(c.values[k] || %{}) != cmp.(v) end)
        |> Map.merge(gone)

      s2 = %{s | last: version, client: %{c | values: values}}

      flag_events =
        cond do
          s.last == nil -> [event("values", nil, %{version: version, flags: values})]
          changed == %{} -> []
          true -> [event("changed", nil, %{version: version, flags: changed})]
        end

      {s2, message_events} = messages(s2, opts)
      {:ok, s2, flag_events ++ message_events}
    end
  end

  defp messages(%{client: %{messages: nil}} = s, _opts), do: {s, []}

  defp messages(%{client: c} = s, opts) do
    %{messages: wire} =
      InApp.for_request(s.auth.env_id, c.ctx,
        include: ["messages"],
        trusted: opts[:trusted],
        user_token: opts[:user_token],
        request: c.request
      )

    now = Map.new(wire, &{&1["id"], &1["version"]})

    shown =
      for m <- wire,
          c.messages[m["id"]] != m["version"],
          do: event("message", nil, Map.put(m, "eligible", true))

    gone =
      for id <- Map.keys(c.messages),
          not Map.has_key?(now, id),
          do: event("message", nil, %{"id" => id, "eligible" => false})

    {%{s | client: %{c | messages: now}}, shown ++ gone}
  end

  defp put(%{last: v} = s, %{version: v}), do: {:ok, s, []}

  defp put(s, snap),
    do: {:ok, %{s | last: snap.version}, [event("put", snap.version, snap.payload)]}

  defp loop(conn, s) do
    receive do
      {:flags_changed, env, v} when env == s.auth.env_id and v > s.last ->
        refresh(conn, s)

      {:uflag_changed, env, _usr} when env == s.auth.env_id and s.client != nil ->
        refresh(conn, s)

      {:iam_changed, env} when env == s.auth.env_id and s.client != nil ->
        refresh(conn, s)

      :ket_flag_ping ->
        heartbeat()

        case recheck(s) do
          :ok ->
            write(conn, s, [ping()])

          {:error, err} ->
            _ = chunk(conn, ["event: error\ndata: ", Jason.encode!(err), "\n\n"])
            conn
        end

      # Bandit's own messages (HTTP/2 window updates, `:plug_conn` notices) stay for Bandit's selective receives
      other
      when not (is_tuple(other) and tuple_size(other) == 2 and
                    elem(other, 0) in [:bandit, :plug_conn]) ->
        loop(conn, s)
    end
  end

  defp refresh(conn, s) do
    case update(s) do
      {:ok, s, events} -> write(conn, s, events)
      {:error, _} -> loop(conn, s)
    end
  end

  defp write(conn, s, []), do: loop(conn, s)

  defp write(conn, s, events) do
    case chunk(conn, events) do
      {:ok, conn} -> loop(conn, s)
      {:error, _} -> conn
    end
  end

  defp recheck(%{auth: a, client: c}) do
    env = a.env_id

    cond do
      not match?({:ok, %{env_id: ^env}}, Keys.authenticate_public(a.token, a[:ip])) ->
        {:error, %{code: :unauthenticated, message: "the key is no longer valid"}}

      a.kind == :pk and c != nil and c.verified and not Keys.verified?(a, a.user_token, c.app) ->
        {:error, %{code: :token_expired, message: "the ket-user-token no longer verifies"}}

      true ->
        :ok
    end
  end

  defp ping, do: event("ping", nil, %{t: System.os_time(:millisecond)})

  defp event(name, nil, data), do: ["event: ", name, "\ndata: ", Jason.encode!(data), "\n\n"]
  defp event(name, id, data), do: ["id: ", Integer.to_string(id), "\n" | event(name, nil, data)]

  defp heartbeat,
    do:
      Process.put(
        :ket_flag_ping,
        Process.send_after(self(), :ket_flag_ping, StreamHub.config(:heartbeat_ms))
      )

  # keep-alive: the next request on this process must not see this stream's timer or changes
  defp cleanup do
    StreamHub.release()

    for k <- [:ket_flag_uflag, :ket_flag_iam] do
      case Process.delete(k) do
        nil -> :ok
        topic -> Phoenix.PubSub.unsubscribe(Ket.PubSub, topic)
      end
    end

    case Process.delete(:ket_flag_ping) do
      nil -> :ok
      ref -> Process.cancel_timer(ref)
    end

    flush()
  end

  defp flush do
    receive do
      {:flags_changed, _, _} -> flush()
      {:uflag_changed, _, _} -> flush()
      {:iam_changed, _} -> flush()
      :ket_flag_ping -> flush()
    after
      0 -> :ok
    end
  end

  defp header(conn, name), do: conn |> get_req_header(name) |> List.first()
end
