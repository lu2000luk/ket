defmodule KetWeb.Edge.ScriptRoute do
  @moduledoc """
  `ANY /c/v1/fn/{script}/{path…}` (02 §11.2, 03 §6.2 `http.route:<METHOD> <path>`): a script's HTTP route.

  Matching: the env's sync `http.route` hooks of `script` (`Ket.Scripts.Dispatch.routes/2`) with the request's
  method (GET, POST, PUT, PATCH, DELETE; HEAD runs the GET route and sends no body) and a pattern whose `:name`
  segments bind one path segment each; a literal segment beats a `:param` one, left to right. A path that only
  other methods match is `405 method_not_allowed` with `Allow` (the methods this caller may use, plus HEAD for a
  GET route); no match at all (path or script) is 404. OPTIONS never reaches here: the edge router answers every
  preflight (it carries no key, so it cannot know the env's routes): it reflects the `Origin` with credentials and
  echoes the requested headers, and the actual response's `cors` decides.

  Auth per the handler's `auth` (default `:sk`): `:sk` only an sk (a pk gets 404, so sk-only routes do not
  leak), `:pk` any key, `:pk_verified` an sk or a pk with a valid `ket-user-token` (`403 identity_unverified`;
  any pk when the env opted out of `require_verified_identity`).

  Per-route options from the declaration (`hook({auth, cors, rateLimit}, fn)`, compiled into the handler):

    * `rate_limit: %{rate: per_second, burst: n, by: :ip | :key | :user}` (default `by: :ip`): a token bucket per
      route and caller on top of the key's bucket, `429 rate_limited` with `Retry-After` (per node, like the
      ingest buckets);
    * `cors: %{origins: ["https://app.example" | "*"], credentials: boolean, expose: [header], max_age: s}`: the
      actual response carries `access-control-allow-origin` = the request's `Origin` when listed (else no CORS
      grant at all, so a browser on another origin cannot read it), `vary: origin`, and the credentials and expose
      headers. Without `cors` the edge's `*` applies.

  The ctx (03 §7 `HttpContext`): `request` `{method, url, path, headers, body | body_base64}` (headers: an allowlist
  plus `x-*`, never `authorization`, `cookie` or `ket-user-token`; a body of at most #{div(128 * 1024, 1024)} KiB,
  else 413; a non-UTF-8 body is `body_base64`), `params`, `query` (the raw query string), `auth` `{kind, keyId}` and
  the verified `user` (`KetWeb.Edge.Compute.user_ctx/2`: the 03 §7 `HookUser` snapshot) or nil.

  The result is `{"status"?, "headers"?, "body"? | "body_base64"?}` (status 200..599, default 200; a string body is
  `text/plain`, any other JSON `application/json`, `body_base64` raw bytes `application/octet-stream`, unless the
  handler sets `content-type`; at most #{div(256 * 1024, 1024)} KiB). Response headers pass an allowlist plus
  `x-*`: no `set-cookie`, hop-by-hop or CORS headers (CORS comes from the route's `cors`). A null result is 204. A
  failed handler (error, timeout, invalid result) is `500 script_error` with `details.status`. Streaming bodies are
  not part of the invoke protocol (03 §4.1): a route answers with one buffered body.
  """
  import Plug.Conn

  alias Ket.{Error, Keys}
  alias Ket.Ingest.{Inflight, RateLimit}
  alias Ket.Scripts.Dispatch
  alias KetWeb.Edge.Compute
  alias KetWeb.Problem

  @max_body 128 * 1024
  @max_response 256 * 1024
  @max_headers 50
  @methods ~w(GET POST PUT PATCH DELETE)
  @req_headers ~w(accept accept-language content-type if-match if-none-match origin referer user-agent)
  @resp_headers ~w(cache-control content-disposition content-language content-type etag expires last-modified
                   location retry-after vary)

  @doc "Serves `/c/v1/fn/{script}/{path…}` (`path`: decoded segments) for the authenticated `/c/v1` caller `a`."
  def call(conn, script, path, a) do
    sub = Compute.verified(a)
    method = if conn.method == "HEAD", do: "GET", else: conn.method

    with {:ok, hook, params, _} <- match(a, sub, script, method, path),
         {:ok, h} <- routed(a, hook, sub, script),
         :ok <- authorize(h, a, sub),
         :ok <- rate(h, hook, a, sub, conn),
         {:ok, body, conn} <- read(conn) do
      conn = conn |> fetch_query_params() |> cors(h[:cors])
      ctx = fn -> ctx(conn, path, params, body, a, sub) end

      # globally unique: a node-local counter repeats after a restart or across nodes, and a repeated idem key turns
      # user.kv writes into silent replays
      trigger = "rte:" <> Ecto.UUID.generate()

      case Dispatch.run(a.env_id, hook, ctx, trigger_id: trigger, user: sub, script: script) do
        {:ok, %{results: [r | _]}} -> respond(conn, r)
        {:ok, %{results: []}} -> send_resp(conn, 204, "")
        :none -> Problem.send(conn, not_found())
        {:error, %Error{details: d}} -> Problem.send(conn, failed(d[:status]))
      end
    else
      {:error, e} ->
        Problem.send(conn, e)

      {:error, e, conn} ->
        Problem.send(conn, e)

      {:not_allowed, allow} ->
        conn |> put_resp_header("allow", allow) |> Problem.send(not_allowed())
    end
  end

  # --- matching ------------------------------------------------------------------------------------------------

  defp match(a, sub, script, method, path) do
    candidates =
      for {"http.route:" <> spec = id, h} <- Dispatch.routes(a.env_id, script),
          [m, pattern] <- [String.split(spec, " ", parts: 2)],
          m in @methods,
          segments <- [String.split(pattern, "/", trim: true)],
          {:ok, params} <- [bind(segments, path, %{})],
          do: {m, Enum.map(segments, &String.starts_with?(&1, ":")), id, params, h}

    case candidates |> Enum.filter(&(elem(&1, 0) == method)) |> Enum.sort_by(&elem(&1, 1)) do
      [{_, _, id, params, h} | _] ->
        {:ok, id, params, h}

      [] ->
        other_methods(candidates, a, sub)
    end
  end

  # auth, rate limit and cors are the declaration of the handler branch routing picks for this caller, not the env
  # set's: a branch may declare the route stricter
  defp routed(a, hook, sub, script) do
    case Dispatch.resolve(a.env_id, hook, user: sub, script: script) do
      [h | _] -> {:ok, h}
      [] -> {:error, not_found()}
    end
  end

  # 405 only for methods this caller could call: an sk-only route stays invisible to a pk
  defp other_methods(candidates, a, sub) do
    case for({m, _, _, _, h} <- candidates, authorize(h, a, sub) == :ok, uniq: true, do: m) do
      [] -> {:error, not_found()}
      ms -> {:not_allowed, ms |> allow() |> Enum.join(", ")}
    end
  end

  defp allow(methods),
    do: Enum.sort(if("GET" in methods, do: ["HEAD" | methods], else: methods))

  defp bind([], [], acc), do: {:ok, acc}
  defp bind([":" <> name | ps], [s | ss], acc), do: bind(ps, ss, Map.put(acc, name, s))
  defp bind([s | ps], [s | ss], acc), do: bind(ps, ss, acc)
  defp bind(_, _, _), do: :error

  defp authorize(h, a, sub) do
    case {h[:auth] || :sk, a.kind} do
      {_, :sk} ->
        :ok

      {:pk, :pk} ->
        :ok

      {:pk_verified, :pk} ->
        if sub || not Keys.require_verified_identity?(a.env_id),
          do: :ok,
          else:
            {:error, Error.new(:identity_unverified, "this route needs a valid ket-user-token")}

      # a pk cannot tell an sk-only route from a missing one
      {:sk, :pk} ->
        {:error, not_found()}
    end
  end

  # --- per-route rate limit and CORS ---------------------------------------------------------------------------

  defp rate(%{rate_limit: %{rate: r} = rl}, hook, a, sub, conn) when is_integer(r) and r > 0 do
    who =
      case rl[:by] || :ip do
        :key -> {:key, a.key_id}
        :user when is_binary(sub) -> {:user, sub}
        _ -> {:ip, RateLimit.ip_bucket(client_ip(conn))}
      end

    case RateLimit.check_bucket({:route, a.env_id, hook, who}, 1, {r, rl[:burst] || r}) do
      :ok ->
        :ok

      {:error, secs} ->
        {:error,
         Error.new(:rate_limited, "this route's rate limit is exceeded", %{retry_after: secs})}
    end
  end

  defp rate(_h, _hook, _a, _sub, _conn), do: :ok

  defp cors(conn, %{origins: origins} = c) when is_list(origins) do
    origin = conn |> get_req_header("origin") |> List.first()

    conn =
      conn
      |> delete_resp_header("access-control-allow-origin")
      |> delete_resp_header("access-control-expose-headers")
      |> put_resp_header("vary", "origin")

    if origin && ("*" in origins or origin in origins),
      do: conn |> put_resp_header("access-control-allow-origin", origin) |> cors_extra(c),
      else: conn
  end

  defp cors(conn, _), do: conn

  defp cors_extra(conn, c) do
    conn =
      if c[:credentials],
        do: put_resp_header(conn, "access-control-allow-credentials", "true"),
        else: conn

    case c[:expose] do
      [_ | _] = hs -> put_resp_header(conn, "access-control-expose-headers", Enum.join(hs, ", "))
      _ -> conn
    end
  end

  # --- request -------------------------------------------------------------------------------------------------

  defp read(conn) do
    # called inside the in-flight slot: a dripped body must not hold it past the deadline
    case Inflight.deadline(Inflight.body_deadline(), fn -> read_body(conn, length: @max_body) end) do
      {:ok, body, conn} ->
        {:ok, body, conn}

      {:more, _, conn} ->
        {:error, Error.new(:payload_too_large, "the request body is too large"),
         put_resp_header(conn, "connection", "close")}

      {:error, _} ->
        {:error, Error.new(:request_timeout, "the request body timed out"), conn}
    end
  end

  defp ctx(conn, path, params, body, a, sub) do
    headers =
      for {k, v} <- conn.req_headers, k in @req_headers or custom?(k), into: %{}, do: {k, v}

    body = if String.valid?(body), do: %{body: body}, else: %{body_base64: Base.encode64(body)}

    %{
      request:
        Map.merge(
          %{
            method: conn.method,
            url: request_url(conn),
            path: "/" <> Enum.join(path, "/"),
            headers: headers
          },
          body
        ),
      params: params,
      query: conn.query_string,
      auth: %{kind: a.kind, keyId: a.key_id},
      user: Compute.user_ctx(a.env_id, sub)
    }
  end

  # --- response ------------------------------------------------------------------------------------------------

  # the body a trusted script's route returns is the feature; Ket types it text/plain or JSON unless the script names a
  # type
  # sobelow_skip ["XSS.SendResp"]
  defp respond(conn, r) do
    case response(r) do
      {:ok, status, headers, body, type} ->
        conn = Enum.reduce(headers, conn, fn {k, v}, c -> put_resp_header(c, k, v) end)

        conn =
          if type && get_resp_header(conn, "content-type") == [],
            do: put_resp_header(conn, "content-type", type),
            else: conn

        empty? = status in [204, 304] or conn.method == "HEAD"
        send_resp(conn, status, if(empty?, do: "", else: body))

      :error ->
        Problem.send(conn, failed(:invalid_result))
    end
  end

  defp response(%{} = r) do
    status = Map.get(r, "status", 200)
    headers = Map.get(r, "headers") || %{}

    with true <- Map.keys(r) -- ~w(status headers body body_base64) == [],
         true <- not (Map.has_key?(r, "body") and Map.has_key?(r, "body_base64")),
         true <- is_integer(status) and status in 200..599,
         true <- is_map(headers) and map_size(headers) <= @max_headers,
         {:ok, body, type} <- body(r),
         true <- byte_size(body) <= @max_response do
      {:ok, status, response_headers(headers), body, type}
    else
      _ -> :error
    end
  end

  defp response(_), do: :error

  defp body(%{"body_base64" => b64}) when is_binary(b64) do
    case Base.decode64(b64) do
      {:ok, bin} -> {:ok, bin, "application/octet-stream"}
      :error -> :error
    end
  end

  defp body(%{"body_base64" => _}), do: :error
  defp body(r), do: text(Map.get(r, "body"))

  defp text(nil), do: {:ok, "", nil}
  defp text(b) when is_binary(b), do: {:ok, b, "text/plain; charset=utf-8"}
  defp text(b), do: {:ok, Jason.encode!(b), "application/json"}

  defp response_headers(headers) do
    for {k, v} <- headers,
        is_binary(k) and is_binary(v),
        k <- [String.downcase(k)],
        (k in @resp_headers or custom?(k)) and Regex.match?(~r/\A[a-z0-9-]{1,100}\z/, k),
        byte_size(v) <= 8192 and not String.contains?(v, ["\r", "\n", <<0>>]),
        do: {k, v}
  end

  defp custom?(k), do: String.starts_with?(k, "x-") and not String.starts_with?(k, "x-forwarded-")

  defp client_ip(conn),
    do:
      Ket.Ingest.client_ip(
        conn.remote_ip,
        conn |> get_req_header("x-forwarded-for") |> List.first()
      )

  defp failed(status),
    do: Error.new(:script_error, "the route handler failed", %{status: status})

  defp not_found, do: Error.new(:not_found, "no such route")
  defp not_allowed, do: Error.new(:method_not_allowed, "the route does not take this method")
end
