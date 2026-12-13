defmodule KetWeb.Admin do
  @moduledoc """
  Admin-port plug (01 §3.2, §12; internal only, never published to the internet):

    * `GET /_health/live`: 200 `{status: "live"}`; 503 `{status: "failed", roles: [...]}` once `Ket.Roles.Keeper`
      gave up on a role, so the orchestrator restarts the node.
    * `GET /_health/ready`: 200/503 with `checks` (`ok` | `down` per check, `Ket.Health`) and `details` for the
      down checks that give a reason (e.g. `batchers: {"events": "failing"}`).
    * `GET /metrics`: Prometheus text (`Ket.Telemetry`, 08 §8.1).
    * `POST /_admin/roles/<role>/restart`: restarts that role subtree now (`Ket.Roles.restart/2`). Accepted from a
      loopback address only (the image has no curl: see the `/dev/tcp` command in `docs/hosting/operations.md`): the admin port has no
      authentication, and a restart drops the role's in-flight work. 200, 404 when this node does not run the role,
      403 from another address.

  Plug opts (tests): `checks:` (readiness check list), `failed:` (0-arity fun → failed roles), `restart:` (1-arity
  fun role → `:ok | {:error, reason}`).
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
  def call(%{request_path: "/_health/live"} = conn, opts) do
    case Keyword.get(opts, :failed, &Ket.Roles.failed/0).() do
      [] -> send_json(conn, 200, %{status: "live"})
      roles -> send_json(conn, 503, %{status: "failed", roles: roles})
    end
  end

  def call(%{request_path: "/_health/ready"} = conn, opts) do
    {ready?, checks, details} =
      Ket.Health.report(Keyword.get_lazy(opts, :checks, &Ket.Health.checks/0))

    status = if ready?, do: "ready", else: "unavailable"
    body = %{status: status, checks: checks}
    body = if details == %{}, do: body, else: Map.put(body, :details, details)
    send_json(conn, if(ready?, do: 200, else: 503), body)
  end

  def call(%{request_path: "/metrics"} = conn, _opts) do
    conn
    |> put_resp_content_type("text/plain; version=0.0.4", "utf-8")
    |> send_resp(200, Ket.Telemetry.export())
  end

  def call(%{method: "POST", path_info: ["_admin", "roles", role, "restart"]} = conn, opts) do
    restart = Keyword.get(opts, :restart, &Ket.Roles.restart/1)

    with {:loopback, true} <- {:loopback, loopback?(conn.remote_ip)},
         {:role, r} when r != nil <- {:role, known_role(role)} do
      case restart.(r) do
        :ok -> send_json(conn, 200, %{status: "restarted", role: r})
        {:error, :not_found} -> send_json(conn, 404, %{error: "this node does not run #{r}"})
        {:error, _} -> send_json(conn, 500, %{error: "restart failed, see the node log"})
      end
    else
      {:loopback, false} ->
        send_json(conn, 403, %{error: "role restarts are accepted from loopback only"})

      {:role, nil} ->
        send_json(conn, 404, %{error: "unknown role"})
    end
  end

  # 01 §10.4: the boot config with secrets and URL credentials redacted; loopback only like the restart command
  def call(%{method: "GET", path_info: ["_admin", "config"]} = conn, opts) do
    if loopback?(conn.remote_ip) do
      config =
        opts
        |> Keyword.get_lazy(:config, fn -> Application.get_env(:ket, :boot, []) end)
        |> Ket.Config.redact()
        |> Map.new(fn {k, v} -> {k, if(is_tuple(v), do: inspect(v), else: v)} end)

      send_json(conn, 200, config)
    else
      send_json(conn, 403, %{error: "the config dump is served to loopback only"})
    end
  end

  def call(conn, _opts), do: send_resp(conn, 404, "")

  # never String.to_atom on request input
  defp known_role(name), do: Enum.find(Ket.Config.roles(), &(Atom.to_string(&1) == name))

  defp loopback?({127, _, _, _}), do: true
  defp loopback?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  defp loopback?({0, 0, 0, 0, 0, 0xFFFF, a, _}), do: div(a, 256) == 127
  defp loopback?(_), do: false

  defp send_json(conn, status, body) do
    conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(body))
  end
end
