defmodule KetWeb.Obs.Metrics do
  @moduledoc """
  `GET /obs/v1/metrics` (21 §5.4): the environment's product metrics as a Prometheus scrape, text exposition format
  0.0.4 or OpenMetrics 1.0 when `Accept` asks for `application/openmetrics-text`. One `product_metrics.values` Op
  call, which reads the values the last computation left on the metric rows: a scrape never queries the analytics
  backend. Errors are plain text with their status.
  """
  import Plug.Conn

  alias Ket.Error
  alias Ket.Obs.ProductMetrics.Exposition
  alias KetWeb.Obs
  alias KetWeb.Plugs.ClientIP

  @doc false
  def error(conn, e), do: Obs.text_error(conn, e)

  @doc false
  # the content type is one of two text formats, never HTML: no XSS
  # sobelow_skip ["XSS.ContentType", "XSS.SendResp"]
  def handle(conn, method, [], ctx) when method in ["GET", "HEAD"] do
    format = conn |> get_req_header("accept") |> List.first() |> Exposition.format()

    case Ket.Ops.run("product_metrics.values", ctx.actor, %{"env_id" => ctx.env.id},
           ip: ClientIP.ip(conn),
           user_agent: conn |> get_req_header("user-agent") |> List.first()
         ) do
      {:ok, %{metrics: metrics}} ->
        conn
        |> put_resp_content_type(Exposition.content_type(format), nil)
        |> put_resp_header("cache-control", "no-store")
        |> send_resp(200, Exposition.render(metrics, format))

      {:error, %Error{} = e} ->
        error(conn, e)
    end
  end

  def handle(conn, _method, [], _ctx),
    do: error(conn, Error.new(:method_not_allowed, "method not allowed"))

  def handle(conn, _method, _path, _ctx), do: error(conn, Error.new(:not_found, "no such route"))
end
