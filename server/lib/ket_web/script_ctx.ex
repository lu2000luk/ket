defmodule KetWeb.ScriptCtx do
  @moduledoc """
  `GET /api/v1/script-ctx/<token>` (public listener, `api` role; 12 §5.3, #233): the whole ctx of an external script
  delivery that was cut to the size limit (`data.ctx_url`). The token is the only credential, works once and expires
  after 15 min; anything else is a 404.
  """
  import Plug.Conn

  alias Ket.Error
  alias Ket.Scripts.External
  alias KetWeb.Problem

  @spec call(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def call(%{method: "GET"} = conn, token) do
    case External.take_ctx(token) do
      {:ok, json} ->
        conn
        |> put_resp_content_type("application/json")
        |> put_resp_header("cache-control", "private, no-store")
        |> put_resp_header("x-content-type-options", "nosniff")
        |> send_resp(200, json)

      :error ->
        Problem.send(
          conn,
          Error.new(:not_found, "this ctx link was already read, has expired or never existed")
        )
    end
  end

  def call(conn, _token),
    do: Problem.send(conn, Error.new(:method_not_allowed, "ctx links are read with GET"))
end
