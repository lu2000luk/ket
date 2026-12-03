defmodule KetWeb.Edge.Computed do
  @moduledoc """
  `/c/v1` (02 §11.2): computed value and user KV reads for apps, with a `ket_pk_` or `ket_sk_` key in
  `authorization: Bearer …` and an optional `ket-user-token`. Access follows `Ket.Computed.Auth`.

  | Route | Returns |
  |---|---|
  | `GET /c/v1/values/{key}` | `{key, value, version, updated_at, expires_at}` of a global value; 404 when missing |
  | `GET /c/v1/users/{app_user_id}/values?keys=a,b` | `{"values": {"a": {…}, "b": null}}` |
  | `POST /c/v1/values:batch_get` `{"items": [{"key", "user"?}]}` | `{"items": [{key, user, value, version, updated_at, expires_at}]}` |
  | `GET /c/v1/users/{app_user_id}/kv?keys=a,b` | `{"values": {"a": {value, version, expires_at}, "b": null}}`; `$` keys are always null |
  | `PUT /c/v1/users/{app_user_id}/kv/{key}` `{"value", "ttl_ms"?, "idem"?}` | the `users.kv_set` Op; `If-Match: <version>` (0: must not exist) |
  | `GET /c/v1/stream?keys=a,b[&user=…]` | SSE change delivery, `KetWeb.Edge.ComputedStream` |
  | `GET /c/v1/socket` | WebSocket change delivery, `KetWeb.Edge.ComputedSocket` |
  | `POST /c/v1/compute:batch` `{"items": [{"key", "params"?}]}` | read-through computed values, `KetWeb.Edge.Compute` |
  | `GET /c/v1/compute/{key}?â€¦params` | read-through computed value, `KetWeb.Edge.Compute` |
  | `ANY /c/v1/fn/{script}/{pathâ€¦}` | a script's `http.route`, `KetWeb.Edge.ScriptRoute` |

  A pk reads a `secret` key like an undefined one (404, or null in a list). A list or batch fails as a whole when
  a `public_verified` key is not readable. At most #{100} keys or items per request. Every read
  carries a strong `ETag` (`"<version>"` for one value, a digest of the keys and versions for a list) and answers
  `If-None-Match` with 304 (ETag polling, 02 §11.3); `Cache-Control: private, max-age=min(time to expiry, 60)`.
  """
  import Plug.Conn

  alias Ket.{Computed, Error, Keys, Ops, UserKV}
  alias Ket.Computed.Auth
  alias Ket.Ingest.{Inflight, RateLimit}
  alias KetWeb.Edge.{Compute, ComputedSocket, ComputedStream, ScriptRoute}
  alias KetWeb.Plugs.ClientIP
  alias KetWeb.Problem

  @max_keys 100
  @max_body 262_144
  @max_age 60

  @doc "Serves a `/c/v1/…` request."
  # the socket authenticates in its first frame (02 §11.3)
  def call(%{method: "GET", path_info: ["c", "v1", "socket"]} = conn),
    do: ComputedSocket.upgrade(conn, client_ip(conn))

  def call(%{path_info: ["c", "v1" | path]} = conn) do
    # URI.decode leaves a malformed escape such as %zz as is (Elixir 1.20): no crash
    path = Enum.map(path, &URI.decode/1)

    case authenticate(conn) do
      {:ok, auth} ->
        route(conn.method, path, conn, auth)

      :error ->
        Problem.send(conn, Error.new(:unauthenticated, "a ket_pk_ or ket_sk_ key is required"))
    end
  end

  defp authenticate(conn) do
    ip = client_ip(conn)

    with "Bearer " <> token <- header(conn, "authorization"),
         {:ok, key} <- Keys.authenticate_public(token, ip),
         do:
           {:ok,
            Map.merge(key, %{token: token, ip: ip, user_token: header(conn, "ket-user-token")})},
         else: (_ -> :error)
  end

  defp route("GET", ["values", key], conn, a) do
    case read_one(a, {key, nil}) do
      {:ok, nil} -> Problem.send(conn, Error.new(:not_found, "no such value"))
      {:ok, e} -> respond(conn, entry_json(e), Computed.etag(e.version), [e])
      {:error, err} -> Problem.send(conn, err)
    end
  end

  defp route("GET", ["stream"], conn, a) do
    conn = fetch_query_params(conn)
    user = conn.query_params["user"]

    with {:ok, keys} <- keys_param(conn),
         true <- is_nil(user) or is_binary(user) do
      ComputedStream.sse(conn, a, for(k <- keys, do: {k, user}), client_ip(conn))
    else
      false -> Problem.send(conn, invalid("user must be one app user id"))
      {:error, err} -> Problem.send(conn, err)
    end
  end

  defp route("GET", ["users", app_user, "values"], conn, a) do
    items = fn keys -> for k <- keys, do: {k, app_user} end

    with {:ok, keys} <- keys_param(conn),
         {:ok, pairs} <- read_all(a, items.(keys)) do
      values = Map.new(pairs, fn {{k, _}, e} -> {k, e && entry_json(e)} end)
      respond(conn, %{values: values}, digest(pairs), Enum.map(pairs, &elem(&1, 1)))
    else
      {:error, err} -> Problem.send(conn, err)
    end
  end

  defp route("POST", ["values:batch_get"], conn, a) do
    with {:ok, body, conn} <- body(conn), do: batch_get(conn, body, a)
  end

  defp route("GET", ["users", app_user, "kv"], conn, a) do
    user = Ket.ID.derive_user(a.env_id, :app_user, app_user)

    with :ok <- Auth.check_kv(a.kind),
         {:ok, keys} <- keys_param(conn),
         {:ok, found} <- UserKV.get_many(a.env_id, user, Enum.reject(keys, &reserved?/1)) do
      pairs = for k <- keys, do: {{k, app_user}, found[k]}

      values =
        Map.new(pairs, fn {{k, _}, e} ->
          {k, e && %{value: e.value, version: e.version, expires_at: e.expires_at}}
        end)

      respond(conn, %{values: values}, digest(pairs), Enum.map(pairs, &elem(&1, 1)))
    else
      {:error, err} -> Problem.send(conn, err)
    end
  end

  defp route("PUT", ["users", app_user, "kv", key], conn, a) do
    with {:ok, body, conn} <- body(conn) do
      with :ok <- Auth.check_kv(a.kind),
           {:ok, %{"value" => value} = b} <- decode(body),
           {:ok, if_match} <- if_match(conn),
           {:ok, actor} <- actor(a),
           {:ok, r} <-
             Ops.run(
               "users.kv_set",
               actor,
               Map.merge(
                 %{
                   env_id: a.env_id,
                   user_id: Ket.ID.derive_user(a.env_id, :app_user, app_user),
                   key: key,
                   value: value
                 },
                 Map.reject(
                   %{if_match: if_match, ttl_ms: b["ttl_ms"], idem: b["idem"]},
                   &is_nil(elem(&1, 1))
                 )
               ),
               ip: conn.remote_ip |> :inet.ntoa() |> to_string()
             ) do
        conn
        |> put_resp_header("etag", Computed.etag(r.version))
        |> json(200, %{key: key, value: r.value, version: r.version})
      else
        {:ok, _} -> Problem.send(conn, invalid("the body must be {\"value\": …}"))
        {:error, err} -> Problem.send(conn, err)
      end
    end
  end

  defp route("GET", ["compute", key], conn, a), do: admit(conn, a, &Compute.call(&1, key, a))

  defp route("POST", ["compute:batch"], conn, a) do
    with {:ok, body, conn} <- body(conn) do
      case decode(body) do
        {:ok, %{"items" => items}} when is_list(items) ->
          admit(conn, a, &Compute.batch(&1, items, a), max(length(items), 1))

        {:ok, _} ->
          Problem.send(conn, invalid(~s(the body must be {"items": [...]})))

        {:error, err} ->
          Problem.send(conn, err)
      end
    end
  end

  defp route(_method, ["fn", script | path], conn, a),
    do: admit(conn, a, &ScriptRoute.call(&1, script, path, a))

  defp route(_method, _path, conn, _a),
    do: Problem.send(conn, Error.new(:not_found, "no such route"))

  # script-backed routes hold a worker: the key's rate bucket and the edge in-flight bound apply (02 Â§6.3)
  defp admit(conn, a, fun, cost \\ 1) do
    with :ok <- RateLimit.check(a, client_ip(conn), cost),
         %Plug.Conn{} = conn <- Inflight.run(fn -> fun.(conn) end) do
      conn
    else
      {:error, secs} ->
        Problem.send(conn, Error.new(:rate_limited, "rate limit exceeded", %{retry_after: secs}))

      :full ->
        Problem.send(
          conn,
          Error.new(:unavailable, "too many requests in flight", %{retry_after: 1})
        )
    end
  end

  # --- reads ---------------------------------------------------------------------------------------------------

  defp batch_get(conn, body, a) do
    with {:ok, items} <- batch_items(body),
         {:ok, pairs} <- read_all(a, items) do
      out = for {{k, u}, e} <- pairs, do: Map.merge(item_json(e), %{key: k, user: u})
      respond(conn, %{items: out}, digest(pairs), Enum.map(pairs, &elem(&1, 1)))
    else
      {:error, err} -> Problem.send(conn, err)
    end
  end

  # [{{key, app_user_id | nil}, entry | nil}]; an undefined, scope-mismatched or (for a pk) secret key is null
  defp read_all(a, items) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
      case read_one(a, item) do
        {:ok, entry} -> {:cont, {:ok, [{item, entry} | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, pairs} -> {:ok, Enum.reverse(pairs)}
      error -> error
    end
  end

  # the definition and the access check come first: a denied read never loads the value
  # 13 §15.2 `computed.read` per key, the script spans of a compute inside it
  defp read_one(a, item) do
    Ket.Trace.span("computed.read", fn -> do_read_one(a, item) end)
  end

  defp do_read_one(a, {key, app_user}) do
    scope = if app_user, do: :user, else: :global

    case Computed.definition(a.env_id, key) do
      %{scope: ^scope} = d ->
        case Auth.check(a.kind, a.env_id, d, a.user_token, app_user) do
          :ok ->
            Computed.get(
              a.env_id,
              key,
              app_user && Ket.ID.derive_user(a.env_id, :app_user, app_user)
            )

          # only a pk is forbidden (a secret key): it reads like an undefined one, so key names do not leak
          {:error, %Error{code: :forbidden}} ->
            {:ok, nil}

          error ->
            error
        end

      _ ->
        {:ok, nil}
    end
  end

  defp keys_param(conn) do
    keys =
      conn
      |> fetch_query_params()
      |> Map.fetch!(:query_params)
      |> Map.get("keys", "")
      |> then(&if(is_binary(&1), do: String.split(&1, ",", trim: true), else: []))

    if keys != [] and length(keys) <= @max_keys,
      do: {:ok, Enum.uniq(keys)},
      else: {:error, invalid("keys must list 1..#{@max_keys} keys")}
  end

  defp batch_items(body) do
    with {:ok, %{"items" => items}} when is_list(items) and items != [] <- decode(body),
         true <- length(items) <= @max_keys,
         true <- Enum.all?(items, &item?/1) do
      {:ok, for(i <- items, do: {i["key"], i["user"]})}
    else
      {:error, _} = error -> error
      _ -> {:error, invalid(~s(items must be 1..#{@max_keys} of {"key", "user"?}))}
    end
  end

  defp item?(%{"key" => k} = i) when is_binary(k),
    do: Map.keys(i) -- ["key", "user"] == [] and (is_nil(i["user"]) or is_binary(i["user"]))

  defp item?(_), do: false

  defp reserved?("$" <> _), do: true
  defp reserved?(_), do: false

  defp actor(a) do
    case Keys.authenticate(a.token, "sdk", a[:ip]) do
      {:ok, actor} -> {:ok, actor}
      :error -> {:error, Error.new(:unauthenticated, "the key is no longer valid")}
    end
  end

  defp if_match(conn) do
    case header(conn, "if-match") do
      nil ->
        {:ok, nil}

      "*" ->
        {:ok, nil}

      v ->
        case Integer.parse(String.trim(v, ~s("))) do
          {n, ""} when n >= 0 -> {:ok, n}
          _ -> {:error, invalid("If-Match must be a version")}
        end
    end
  end

  defp body(conn) do
    case read_body(conn, length: @max_body) do
      {:ok, body, conn} ->
        {:ok, body, conn}

      {:more, _, conn} ->
        conn
        |> put_resp_header("connection", "close")
        |> Problem.send(Error.new(:payload_too_large, "the request body is too large"))

      {:error, _} ->
        Problem.send(conn, Error.new(:request_timeout, "the request body timed out"))
    end
  end

  defp decode(body) do
    case Jason.decode(body) do
      {:ok, %{} = map} -> {:ok, map}
      _ -> {:error, invalid("the body must be a JSON object")}
    end
  end

  # --- responses -----------------------------------------------------------------------------------------------

  defp entry_json(e),
    do: %{
      key: e.key,
      value: e.value,
      version: e.version,
      updated_at: e.updated_at,
      expires_at: e.expires_at
    }

  defp item_json(nil), do: %{value: nil, version: nil, updated_at: nil, expires_at: nil}
  defp item_json(e), do: Map.delete(entry_json(e), :key)

  # a strong validator of a list: changes when any key's version, or its presence, changes
  defp digest(pairs) do
    term = for {item, e} <- pairs, do: {item, e && e.version}

    hash =
      :crypto.hash(:sha256, :erlang.term_to_binary(term)) |> Base.url_encode64(padding: false)

    ~s("#{binary_part(hash, 0, 22)}")
  end

  defp respond(conn, body, etag, entries) do
    conn =
      conn
      |> put_resp_header("etag", etag)
      |> put_resp_header("cache-control", "private, max-age=#{max_age(entries)}")

    if not_modified?(conn, etag),
      do: send_resp(conn, 304, ""),
      else: json(conn, 200, body)
  end

  defp max_age(entries) do
    now = DateTime.utc_now()

    for(%{expires_at: %DateTime{} = exp} <- entries, do: DateTime.diff(exp, now))
    |> Enum.reduce(@max_age, &min/2)
    |> max(0)
  end

  # If-None-Match uses the weak comparison (RFC 9110 §13.1.2)
  defp not_modified?(conn, etag) do
    case header(conn, "if-none-match") do
      nil ->
        false

      v ->
        v
        |> String.split(",")
        |> Enum.map(&(&1 |> String.trim() |> String.replace_prefix("W/", "")))
        |> Enum.any?(&(&1 == etag or &1 == "*"))
    end
  end

  defp invalid(msg), do: Error.new(:invalid_input, msg)

  defp client_ip(conn), do: ClientIP.ip(conn)

  defp header(conn, name), do: conn |> get_req_header(name) |> List.first()

  defp json(conn, status, body),
    do:
      conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(body))
end
