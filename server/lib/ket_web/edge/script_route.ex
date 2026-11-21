defmodule KetWeb.Edge.ScriptRoute do
  @moduledoc """
  `ANY /c/v1/fn/{script}/{path…}` (02 §11.2, 03 §6.2 `http.route:<METHOD> <path>`): a script's HTTP route.

  Matching: the env's sync `http.route` hooks of `script` (`Ket.Scripts.Dispatch.routes/2`) with the request's
  method (GET, POST, PUT, PATCH, DELETE) and a pattern whose `:name` segments bind one path segment each; a literal
  segment beats a `:param` one, left to right. No match (other method, path or script) is 404.

  Auth per the handler's `auth` (default `:sk`): `:sk` only an sk (a pk gets 404, so sk-only routes do not
  leak), `:pk` any key, `:pk_verified` an sk or a pk with a valid `ket-user-token` (`403 identity_unverified`;
  any pk when the env opted out of `require_verified_identity`).

  The ctx (03 §7 `HttpContext`): `request` `{method, path, headers, body | body_base64}` (headers: an allowlist plus
  `x-*`, never `authorization`, `cookie` or `ket-user-token`; a body of at most #{div(128 * 1024, 1024)} KiB, else 413),
  `params`, `query` (the raw query string), `auth` `{kind, keyId}` and the verified `user` or nil.

  The result is `{"status"?, "headers"?, "body"?}` (status 200..599, default 200; a string body is
  `text/plain`, any other JSON `application/json`, unless the handler sets `content-type`; at most
  #{div(256 * 1024, 1024)} KiB). Response headers pass an allowlist plus `x-*`: no `set-cookie`, hop-by-hop or CORS
  headers (the edge sets CORS). A null result is 204. A failed handler (error, timeout, invalid result) is
  `500 script_error` with `details.status`.
  """
  import Plug.Conn

  alias Ket.{Error, Keys}
  alias Ket.Scripts.Dispatch
  alias KetWeb.Edge.Compute
  alias KetWeb.Problem

  @max_body 128 * 1024
  @max_response 256 * 1024
  @max_headers 50
  @req_headers ~w(accept accept-language content-type if-match if-none-match origin referer user-agent)
  @resp_headers ~w(cache-control content-disposition content-language content-type etag expires last-modified
                   location retry-after vary)

  @doc "Serves `/c/v1/fn/{script}/{path…}` (`path`: decoded segments) for the authenticated `/c/v1` caller `a`."
  def call(conn, script, path, a) do
    sub = Compute.verified(a)

    with {:ok, hook, params, h} <- match(a.env_id, script, conn.method, path),
         :ok <- authorize(h, a, sub),
         {:ok, body, conn} <- read(conn) do
      conn = fetch_query_params(conn)
      ctx = fn -> ctx(conn, path, params, body, a, sub) end
      trigger = "rte:" <> Integer.to_string(System.unique_integer([:positive]))

      case Dispatch.run(a.env_id, hook, ctx, trigger_id: trigger, user: sub, script: script) do
        {:ok, %{results: [r | _]}} -> respond(conn, r)
        {:ok, %{results: []}} -> send_resp(conn, 204, "")
        :none -> Problem.send(conn, not_found())
        {:error, %Error{details: d}} -> Problem.send(conn, failed(d[:status]))
      end
    else
      {:error, e} -> Problem.send(conn, e)
      {:error, e, conn} -> Problem.send(conn, e)
    end
  end

  # --- matching ------------------------------------------------------------------------------------------------

  defp match(env_id, script, method, path) do
    candidates =
      for {"http.route:" <> spec = id, h} <- Dispatch.routes(env_id, script),
          [^method, pattern] <- [String.split(spec, " ", parts: 2)],
          segments <- [String.split(pattern, "/", trim: true)],
          {:ok, params} <- [bind(segments, path, %{})],
          do: {Enum.map(segments, &String.starts_with?(&1, ":")), id, params, h}

    case Enum.sort_by(candidates, &elem(&1, 0)) do
      [{_, id, params, h} | _] -> {:ok, id, params, h}
      [] -> {:error, not_found()}
    end
  end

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

  # --- request -------------------------------------------------------------------------------------------------

  defp read(conn) do
    case read_body(conn, length: @max_body) do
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
          %{method: conn.method, path: "/" <> Enum.join(path, "/"), headers: headers},
          body
        ),
      params: params,
      query: conn.query_string,
      auth: %{kind: a.kind, keyId: a.key_id},
      user: Compute.user_ctx(a.env_id, sub)
    }
  end

  # --- response ------------------------------------------------------------------------------------------------

  defp respond(conn, r) do
    case response(r) do
      {:ok, status, headers, body, type} ->
        conn = Enum.reduce(headers, conn, fn {k, v}, c -> put_resp_header(c, k, v) end)

        conn =
          if type && get_resp_header(conn, "content-type") == [],
            do: put_resp_header(conn, "content-type", type),
            else: conn

        send_resp(conn, status, if(status in [204, 304], do: "", else: body))

      :error ->
        Problem.send(conn, failed(:invalid_result))
    end
  end

  defp response(%{} = r) do
    status = Map.get(r, "status", 200)
    headers = Map.get(r, "headers") || %{}

    with true <- Map.keys(r) -- ~w(status headers body) == [],
         true <- is_integer(status) and status in 200..599,
         true <- is_map(headers) and map_size(headers) <= @max_headers,
         {:ok, body, type} <- body(Map.get(r, "body")),
         true <- byte_size(body) <= @max_response do
      {:ok, status, response_headers(headers), body, type}
    else
      _ -> :error
    end
  end

  defp response(_), do: :error

  defp body(nil), do: {:ok, "", nil}
  defp body(b) when is_binary(b), do: {:ok, b, "text/plain; charset=utf-8"}
  defp body(b), do: {:ok, Jason.encode!(b), "application/json"}

  defp response_headers(headers) do
    for {k, v} <- headers,
        is_binary(k) and is_binary(v),
        k <- [String.downcase(k)],
        (k in @resp_headers or custom?(k)) and Regex.match?(~r/\A[a-z0-9-]{1,100}\z/, k),
        byte_size(v) <= 8192 and not String.contains?(v, ["\r", "\n", <<0>>]),
        do: {k, v}
  end

  defp custom?(k), do: String.starts_with?(k, "x-") and not String.starts_with?(k, "x-forwarded-")

  defp failed(status),
    do: Error.new(:script_error, "the route handler failed", %{status: status})

  defp not_found, do: Error.new(:not_found, "no such route")
end
