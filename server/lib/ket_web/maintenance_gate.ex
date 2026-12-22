defmodule KetWeb.MaintenanceGate do
  @moduledoc """
  The public listener's maintenance check (13 §8.6), run by `KetWeb.PathDispatch` before routing; free while
  nothing is in maintenance (`Ket.Maintenance.active?/0`).

    * **Instance maintenance**: `503 maintenance` with `Retry-After: 60` on every path except `/api/v1/*` (the Ops
      router and MCP check each Op: only `maintenance_ok` Ops run; sign-in, `GET /api/v1/instance` and restore
      uploads pass) and `/mcp`.
    * **Environment maintenance**: a request whose key (Bearer, Basic user, the AI proxy's `x-api-key`,
      `x-goog-api-key` and WebSocket subprotocol, or the `k`/`api_key`/`sentry_key`/`key` query parameter) belongs to an environment in maintenance answers 503; environment-scoped Ops answer it in
      `Ket.Ops`. Other environments are not touched.
  """
  import Plug.Conn

  @blocked_api ~w(objects icons oauth)

  @doc "`{:ok, conn}` to go on, or `{:error, %Ket.Error{}}` to answer."
  @spec check(Plug.Conn.t()) :: {:ok, Plug.Conn.t()} | {:error, Ket.Error.t()}
  def check(conn) do
    if Ket.Maintenance.active?(), do: gate(conn, Ket.Maintenance.state()), else: {:ok, conn}
  end

  defp gate(conn, %{instance: info}) when info != nil do
    if passes?(conn.path_info),
      do: {:ok, conn},
      else: with(:ok <- Ket.Maintenance.check([]), do: {:ok, conn})
  end

  defp gate(conn, _state) do
    conn = query(conn)

    with t when is_binary(t) <- token(conn),
         env_ids when is_list(env_ids) <- env_ids(t),
         {:error, _} = e <- Ket.Maintenance.check(env_ids) do
      e
    else
      _ -> {:ok, conn}
    end
  end

  # a bound key (28 §6.1) authenticates only on its own path, but its environment is in maintenance all the same
  defp env_ids(token) do
    with :error <- Ket.Keys.authenticate(token),
         {:ok, %{env_id: env_id}} <- Ket.Keys.authenticate_bound(token, nil) do
      [env_id]
    else
      {:ok, %{env_ids: env_ids}} -> env_ids
      _ -> nil
    end
  end

  # a malformed query string is the route's own 400 to give
  defp query(conn) do
    fetch_query_params(conn)
  rescue
    _ -> conn
  end

  # the Ops router and MCP check maintenance per Op; dashboard sign-in and restore uploads pass
  defp passes?(["api", "v1", top | _]), do: top not in @blocked_api
  defp passes?(["mcp"]), do: true
  defp passes?(_path), do: false

  defp token(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> t | _] -> t
      ["Basic " <> b64 | _] -> basic_user(b64)
      _ -> other_key(conn)
    end
  end

  # the AI proxy's carriers (`KetWeb.AI`): Anthropic and Gemini SDK headers, `?key=`, the WebSocket subprotocol
  defp other_key(conn) do
    KetWeb.AI.header(conn, "x-api-key") || KetWeb.AI.header(conn, "x-goog-api-key") ||
      query_key(conn.query_params) || KetWeb.AI.subprotocol_key(conn)
  end

  defp query_key(%Plug.Conn.Unfetched{}), do: nil
  defp query_key(q), do: q["k"] || q["api_key"] || q["sentry_key"] || q["key"]

  defp basic_user(b64) do
    with {:ok, decoded} <- Base.decode64(String.trim_trailing(b64, "="), padding: false),
         [user | _] <- String.split(decoded, ":", parts: 2) do
      user
    else
      _ -> nil
    end
  end
end
