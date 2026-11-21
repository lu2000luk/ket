defmodule KetWeb.Problem do
  @moduledoc "RFC 9457 `application/problem+json` for a `%Ket.Error{}` (01 §9.2)."
  import Plug.Conn

  @spec send(Plug.Conn.t(), Ket.Error.t()) :: Plug.Conn.t()
  def send(conn, %Ket.Error{} = e) do
    body = %{
      type: "urn:ket:error:#{e.code}",
      title: e.message,
      status: e.status,
      code: e.code,
      details: Map.delete(e.details, :retry_after)
    }

    conn
    |> retry_after(e.details[:retry_after])
    |> put_resp_content_type("application/problem+json")
    |> send_resp(e.status, Jason.encode!(body))
  end

  defp retry_after(conn, nil), do: conn
  defp retry_after(conn, secs), do: put_resp_header(conn, "retry-after", to_string(secs))
end
