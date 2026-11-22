defmodule KetWeb.RequestId do
  @moduledoc """
  `x-request-id` in and out (01 §9.4): the client's own (1 to 128 characters of `A-Za-z0-9._:-`) or a new one, set
  on the response and returned so the caller can put it on the actor (audit, logs).
  """
  import Plug.Conn

  @valid ~r/\A[A-Za-z0-9._:-]{1,128}\z/

  @spec put(Plug.Conn.t()) :: {Plug.Conn.t(), String.t()}
  def put(conn) do
    id =
      case get_req_header(conn, "x-request-id") do
        [id | _] -> if Regex.match?(@valid, id), do: id, else: new()
        [] -> new()
      end

    {put_resp_header(conn, "x-request-id", id), id}
  end

  defp new, do: Base.url_encode64(:crypto.strong_rand_bytes(15))
end
