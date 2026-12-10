defmodule KetWeb.RailwayOAuth do
  @moduledoc """
  `GET /oauth/railway/callback` (27 §16 idea 12): where Railway returns the browser after Sign in with Railway. The
  admin's `ket_session` cookie is the actor; `railway_oauth.complete` checks it is the admin who started the
  sign-in (`state`), exchanges `code` and stores the connection. Answers a 302 to the dashboard:
  `/?railway=connected`, or `/?railway_error=<code>` (Railway's `error`, or the Ket error code). The dashboard page
  that reads them is #575.
  """
  import Plug.Conn

  alias Ket.Error
  alias Ket.Railway.OAuth
  alias KetWeb.Session

  @spec call(Plug.Conn.t()) :: Plug.Conn.t()
  def call(%{method: "GET"} = conn) do
    conn = fetch_query_params(conn)
    q = conn.query_params

    result =
      with :ok <- railway_error(q),
           {:ok, p} <- OAuth.pending(q["state"]),
           {:ok, actor} <- actor(conn, p["org_id"]),
           {:ok, _} <-
             Ket.Ops.run("railway_oauth.complete", actor, %{
               "org_id" => p["org_id"],
               "state" => q["state"],
               "code" => q["code"]
             }),
           do: :ok

    case result do
      :ok -> redirect(conn, "/?railway=connected")
      {:error, %Error{} = e} -> redirect(conn, "/?railway_error=" <> to_string(e.code))
      {:error, code} -> redirect(conn, "/?railway_error=" <> URI.encode_www_form(code))
    end
  end

  def call(conn), do: conn |> put_resp_header("allow", "GET") |> send_resp(405, "")

  defp railway_error(%{"error" => e}) when is_binary(e), do: {:error, String.slice(e, 0, 64)}
  defp railway_error(%{"code" => c, "state" => s}) when is_binary(c) and is_binary(s), do: :ok

  defp railway_error(_q),
    do: {:error, Error.new(:invalid_input, "the callback needs code and state")}

  defp actor(conn, org_id) do
    case Session.rest_actor(conn) do
      {:ok, actor, _token} -> Session.place(conn, actor, %{"org_id" => org_id})
      :none -> {:error, Error.new(:unauthenticated, "sign in first")}
      {:error, _} = e -> e
    end
  end

  defp redirect(conn, to) do
    conn
    |> put_resp_header("location", to)
    |> put_resp_header("referrer-policy", "no-referrer")
    |> put_resp_header("cache-control", "no-store")
    |> send_resp(302, "")
  end
end
