defmodule KetWeb.Problem do
  @moduledoc """
  RFC 9457 `application/problem+json` for a `%Ket.Error{}` (01 §9.2, 08 §3.4): `type` `urn:ket:error:<code>`,
  `title`, `status`, `code`, `cause` and `fix` (`Ket.Error.explain/1`), `details` and `request_id` (the `req_` id of
  `KetWeb.RequestId.start/1`, or the response's `x-request-id` for a router called directly). The code is the trace's
  `response.error_code`.
  """
  import Plug.Conn

  @spec send(Plug.Conn.t(), Ket.Error.t()) :: Plug.Conn.t()
  def send(conn, %Ket.Error{} = e) do
    request_id =
      KetWeb.RequestId.id(conn) || conn |> get_resp_header("x-request-id") |> List.first()

    Ket.Trace.var("response.error_code", Atom.to_string(e.code))

    conn
    |> retry_after(e.details[:retry_after])
    |> put_resp_content_type("application/problem+json")
    |> send_resp(e.status, Jason.encode!(body(e, request_id)))
  end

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
