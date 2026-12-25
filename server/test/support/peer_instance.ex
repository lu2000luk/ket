defmodule Ket.Test.PeerInstance do
  @moduledoc """
  A second Ket instance for the Ket-to-Ket tests (21 §16): the real public listener (`KetWeb.PathDispatch`, Bandit on
  port 0) over the test's own database, which answers as another instance: this instance's id in response bodies is
  replaced by `id`. So one test plays both sides through real HTTP, keys and Ops.

  `become/2` changes the id (a reinstalled peer), `patch/2` runs a function over every JSON answer of
  `/api/v1/peering/*` (a newer or odd peer), `down/2` makes it answer 503 (`:refuse`: nothing is done, `:lose`: it is
  done and only the answer is lost; `false`: up again), `calls/1` lists `%{method, path, headers, status}` in order.
  """
  # test-only code: unchecked boundary
  use Boundary, check: [in: false, out: false]

  import Plug.Conn

  alias Ket.Peering.Instance

  @behaviour Plug

  def start(id \\ Ecto.UUID.generate()) do
    # loopback stays blocked for everybody else
    Application.put_env(:ket, Ket.Peering, allow_hosts: ["127.0.0.1"])
    {:ok, agent} = Agent.start(fn -> %{id: id, patch: nil, down: false, calls: []} end)

    {:ok, bandit} =
      Bandit.start_link(plug: {__MODULE__, agent}, port: 0, ip: :loopback, startup_log: false)

    Process.unlink(bandit)
    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)
    %{agent: agent, bandit: bandit, id: id, url: "http://127.0.0.1:#{port}"}
  end

  def stop(%{agent: a, bandit: b}) do
    Application.delete_env(:ket, Ket.Peering)
    if Process.alive?(b), do: Supervisor.stop(b)
    if Process.alive?(a), do: Agent.stop(a)
    :ok
  end

  def become(%{agent: a}, id), do: Agent.update(a, &%{&1 | id: id})
  def patch(%{agent: a}, fun), do: Agent.update(a, &%{&1 | patch: fun})
  def down(%{agent: a}, how), do: Agent.update(a, &%{&1 | down: how})
  def calls(%{agent: a}), do: Agent.get(a, &Enum.reverse(&1.calls))

  @impl Plug
  def init(agent), do: agent

  @impl Plug
  def call(conn, agent) do
    conn = register_before_send(conn, &answer(&1, agent))

    if Agent.get(agent, & &1.down) == :refuse,
      do: send_resp(conn, 503, ""),
      else: KetWeb.PathDispatch.call(conn, KetWeb.PathDispatch.init([]))
  end

  defp answer(conn, agent) do
    call =
      Map.take(conn, [:method, :status])
      |> Map.merge(%{path: conn.request_path, headers: conn.req_headers})

    %{id: id, patch: patch, down: down} = Agent.get(agent, & &1)
    conn = if down == :lose, do: %{conn | status: 503}, else: conn
    Agent.update(agent, &%{&1 | calls: [call | &1.calls]})

    body =
      (conn.resp_body || "")
      |> IO.iodata_to_binary()
      |> String.replace(Instance.id(), id)

    %{conn | resp_body: patched(body, patch, conn.request_path)}
  end

  defp patched(body, fun, "/api/v1/peering/" <> _) when is_function(fun, 1),
    do: body |> Jason.decode!() |> fun.() |> Jason.encode!()

  defp patched(body, _fun, _path), do: body
end
