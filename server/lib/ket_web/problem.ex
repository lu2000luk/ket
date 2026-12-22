defmodule KetWeb.Problem do
  @moduledoc """
  RFC 9457 `application/problem+json` for a `%Ket.Error{}` (01 §9.2, 08 §3.4): `type` `urn:ket:error:<code>`,
  `title`, `status`, `code`, `cause` and `fix` (`Ket.Error.explain/1`), `details` and `request_id` (the `req_` id of
  `KetWeb.RequestId.start/1`, or the response's `x-request-id` for a router called directly). The code is the trace's
  `response.error_code`. On the edge paths only a `ket_sk_` caller gets the fix's `command`, `setting` and `page`.
  """
  import Plug.Conn

  # the paths `KetWeb.PathDispatch` serves with the edge role
  @edge ~w(i f c u ofrep otlp r l p)

  @spec send(Plug.Conn.t(), Ket.Error.t()) :: Plug.Conn.t()
  def send(conn, %Ket.Error{} = e) do
    request_id =
      KetWeb.RequestId.id(conn) || conn |> get_resp_header("x-request-id") |> List.first()

    Ket.Trace.var("response.error_code", Atom.to_string(e.code))

    conn
    |> retry_after(e.details[:retry_after])
    |> put_resp_content_type("application/problem+json")
    |> send_resp(e.status, Jason.encode!(e |> body(request_id) |> for_caller(conn)))
  end

  # visitors of a customer's site read these answers (a `ket_pk_` key or none): no commands, settings or dashboard
  # pages of the operator
  defp for_caller(body, %{path_info: [prefix | _]} = conn) when prefix in @edge do
    case get_req_header(conn, "authorization") do
      ["Bearer ket_sk_" <> _ | _] -> body
      _ -> %{body | fix: Map.drop(body.fix, [:command, :setting, :page])}
    end
  end

  defp for_caller(body, _conn), do: body

  @doc "The problem document of `e` as a map (also one failed item of `POST /api/v1/batch`)."
  @spec body(Ket.Error.t(), String.t() | nil) :: map()
  def body(%Ket.Error{} = e, request_id \\ nil) do
    %{cause: cause, fix: fix} = Ket.Error.explain(e)

    body = %{
      type: "urn:ket:error:#{e.code}",
      title: e.message,
      status: e.status,
      code: e.code,
      cause: cause,
      fix: fix,
      details: Map.drop(e.details, [:retry_after, :fix])
    }

    if request_id, do: Map.put(body, :request_id, request_id), else: body
  end

  @doc "The data of an SSE `error` event: code, message, cause and fix."
  @spec event(Ket.Error.t()) :: map()
  def event(%Ket.Error{} = e),
    do: Map.merge(%{code: e.code, message: e.message}, Ket.Error.explain(e))

  defp retry_after(conn, nil), do: conn
  defp retry_after(conn, secs), do: put_resp_header(conn, "retry-after", to_string(secs))
end
