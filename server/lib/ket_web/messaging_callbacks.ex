defmodule KetWeb.MessagingCallbacks do
  @moduledoc """
  `POST /api/v1/messaging/callbacks/<provider>/<chn_id>` (05 §11.4): a provider's delivery events (SES through SNS,
  Postmark, Resend, SendGrid, Mailgun). No session or key: the connection's own callback credentials authenticate
  the request (`Ket.Messaging.Callbacks`). The raw body (at most 1 MiB) is what the signatures cover. `200
  {"events", "applied"}`; a bad signature is 401, so the provider's retry cannot pass either.
  """
  import Plug.Conn

  alias Ket.Error
  alias Ket.Messaging.Callbacks
  alias KetWeb.Problem

  @max_body 1_048_576

  @spec call(Plug.Conn.t(), String.t(), String.t()) :: Plug.Conn.t()
  def call(%{method: "POST"} = conn, provider, id) do
    case read_body(conn, length: @max_body, read_length: 65_536, read_timeout: 15_000) do
      {:ok, body, conn} ->
        headers = Map.new(conn.req_headers)

        case Callbacks.handle(provider, id, %{headers: headers, body: body}) do
          {:ok, out} ->
            conn
            |> put_resp_content_type("application/json")
            |> send_resp(200, Jason.encode!(out))

          {:error, %Error{} = e} ->
            Problem.send(conn, e)
        end

      {:more, _, conn} ->
        Problem.send(conn, Error.new(:invalid_input, "the callback body is over 1 MiB"))

      {:error, _} ->
        Problem.send(conn, Error.new(:invalid_input, "the callback body could not be read"))
    end
  end

  def call(conn, _provider, _id),
    do: Problem.send(conn, Error.new(:method_not_allowed, "callbacks are POSTed"))
end
