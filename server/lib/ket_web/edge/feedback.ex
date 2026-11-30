defmodule KetWeb.Edge.Feedback do
  @moduledoc """
  `GET /i/v1/feedback/config` (06 §3.6 SDK delivery): the widget config of the key's environment
  (`Ket.Feedback.config/1`: `version`, `kinds`, `sentiment_options`, `email_field`, `screenshots`, `consent_text`,
  `look`),
  with a pk or sk key (`Authorization: Bearer` or `?k=`). `ETag` is the config version (`If-None-Match` → 304) and
  `Cache-Control: private, max-age=60` (`Vary: Authorization`: never shared across keys), so a widget opening often
  costs one read a minute. A per env and IP bucket (10/s, burst 60) bounds what a loop can cost the app DB.
  """
  import Plug.Conn

  alias Ket.{Error, Ingest}
  alias Ket.Ingest.RateLimit

  @spec config(Plug.Conn.t()) :: Plug.Conn.t()
  def config(conn) do
    conn = fetch_query_params(conn)
    ip = Ingest.client_ip(conn.remote_ip, header(conn, "x-forwarded-for"))

    with {:ok, %{env_id: env_id}} <- Ingest.early_auth(token(conn), :feedback_config, ip),
         :ok <- rate(env_id, ip),
         %{} = cfg <- Ket.Feedback.config(env_id) do
      etag = ~s("#{cfg["version"]}")

      conn =
        conn
        |> put_resp_header("etag", etag)
        |> put_resp_header("cache-control", "private, max-age=60")
        |> put_resp_header("vary", "authorization")

      if header(conn, "if-none-match") == etag,
        do: send_resp(conn, 304, ""),
        else:
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(200, Jason.encode!(cfg))
    else
      {:ok, nil} ->
        KetWeb.Problem.send(conn, Error.new(:unauthenticated, "missing or invalid key"))

      {:error, %Error{} = e} ->
        KetWeb.Problem.send(conn, e)

      nil ->
        KetWeb.Problem.send(conn, Error.new(:not_found, "no such environment"))
    end
  end

  defp rate(env_id, ip) do
    case RateLimit.check_bucket({:feedback_config, env_id, ip}, 1, {10, 60}) do
      :ok ->
        :ok

      {:error, secs} ->
        {:error,
         Error.new(:rate_limited, "feedback config rate limit exceeded", %{retry_after: secs})}
    end
  end

  defp token(conn) do
    case header(conn, "authorization") do
      "Bearer " <> t -> t
      _ -> conn.query_params["k"]
    end
  end

  defp header(conn, name), do: conn |> get_req_header(name) |> List.first()
end
