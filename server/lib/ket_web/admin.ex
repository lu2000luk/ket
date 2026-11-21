defmodule KetWeb.Admin do
  @moduledoc """
  Admin-port plug (01 §3.2): `/_health/live` and `/_health/ready`. `/metrics` lands with observability.
  """
  @behaviour Plug
  import Plug.Conn

  @doc "Bandit child spec for the admin listener."
  def child_spec(port) do
    # ip :any so the container's own healthcheck and the compose port mapping reach it
    Supervisor.child_spec({Bandit, plug: __MODULE__, port: port, ip: :any}, id: __MODULE__)
  end

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%{request_path: "/_health/live"} = conn, _opts),
    do: send_json(conn, 200, %{status: "live"})

  def call(%{request_path: "/_health/ready"} = conn, opts) do
    {ready?, checks} = Ket.Health.ready(Keyword.get_lazy(opts, :checks, &Ket.Health.checks/0))
    status = if ready?, do: "ready", else: "unavailable"
    send_json(conn, if(ready?, do: 200, else: 503), %{status: status, checks: checks})
  end

  def call(conn, _opts), do: send_resp(conn, 404, "")

  defp send_json(conn, status, body) do
    conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(body))
  end
end
