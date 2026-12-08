defmodule KetWeb.MessageLinks do
  @moduledoc """
  `GET /l/v1/c/<token>` (05 §11.3 step 10, §14.2): a click on a link of a sent message. The token is signed
  (`Ket.Messaging.Links`) and carries the delivery id, the link's index and the URL, so the redirect needs no
  lookup; the delivery moves to `clicked` (once, after it was sent; later clicks are logged for the totals, each
  with the link's index) and the answer is a `302` to the URL. A bad or tampered token is a 404.
  """
  import Plug.Conn

  alias Ket.Error
  alias Ket.Messaging.{Deliveries, Links}
  alias KetWeb.Problem

  @spec call(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def call(%{method: m} = conn, token) when m in ["GET", "HEAD"] do
    case Links.verify_click(token) do
      {:ok, %{delivery_id: dlv, index: i, url: url}} ->
        if m == "GET", do: clicked(dlv, i)

        conn
        |> put_resp_header("location", url)
        |> put_resp_header("cache-control", "no-store")
        |> put_resp_header("referrer-policy", "no-referrer")
        |> send_resp(302, "")

      :error ->
        Problem.send(conn, Error.new(:not_found, "unknown link"))
    end
  end

  def call(conn, _token),
    do: Problem.send(conn, Error.new(:method_not_allowed, "links are opened with GET"))

  # the analytics row names the link (22 §6.1 clicks per link)
  defp clicked(dlv, i) do
    Deliveries.clicked(dlv, i)
  rescue
    # the redirect never fails over the delivery log
    _ -> :ok
  end
end
