defmodule KetWeb.MessagingCallbacks do
  @moduledoc """
  `POST /api/v1/messaging/callbacks/<provider>/<chn_id>` (05 §11.4): a provider's delivery events (SES through SNS,
  Postmark, Resend, SendGrid, Mailgun). No session or key: the connection's own callback credentials authenticate
  the request (`Ket.Messaging.Callbacks`). The raw body (at most 1 MiB) is what the signatures cover. `200
  {"events", "applied"}`; a bad signature is 401, so the provider's retry cannot pass either. A script provider
  (`/callbacks/script/<chn_id>`, 05 §11.4.1) verifies in its callback hook and may choose the answer
  (`response: {status, body}`, sent as text/plain); a failing hook is 500 so the provider retries.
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
        req = %{
          method: conn.method,
          headers: Map.new(conn.req_headers),
          query: query(conn.query_string),
          body: body
        }

        case Callbacks.handle(provider, id, req) do
          # a script provider's callback chose the answer (05 §11.4.1)
          {:ok, %{response: %{"status" => status} = r}} ->
            conn
            |> put_resp_content_type("text/plain")
            |> send_resp(status, r["body"] || "")

          {:ok, out} ->
            conn
            |> put_resp_content_type("application/json")
            |> send_resp(200, Jason.encode!(Map.delete(out, :response)))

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

  # a malformed query string is no reason to refuse a signed callback
  defp query(qs) do
    URI.decode_query(qs)
  rescue
    _ -> %{}
  end
end
