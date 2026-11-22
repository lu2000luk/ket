defmodule Ket.AI.RelayTest do
  # Relay.read_body/3 against a raw TCP upstream (no Plug: the drip must be byte-exact)
  use ExUnit.Case, async: false

  alias Ket.AI.Relay

  setup do
    previous = Application.get_env(:ket, Ket.AI)
    Application.put_env(:ket, Ket.AI, allow_hosts: ["127.0.0.1"])

    on_exit(fn ->
      if previous,
        do: Application.put_env(:ket, Ket.AI, previous),
        else: Application.delete_env(:ket, Ket.AI)
    end)
  end

  # answers one request with a chunked body that drips one byte every 100 ms, 30 times
  defp drip_server do
    {:ok, l} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(l)

    spawn_link(fn ->
      {:ok, s} = :gen_tcp.accept(l)
      {:ok, _req} = :gen_tcp.recv(s, 0)
      :gen_tcp.send(s, "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n")

      Enum.each(1..30, fn _ ->
        Process.sleep(100)
        :gen_tcp.send(s, "1\r\na\r\n")
      end)

      :gen_tcp.send(s, "0\r\n\r\n")
      Process.sleep(5_000)
    end)

    port
  end

  test "read_body/3 enforces its total timeout while the upstream keeps dripping bytes" do
    port = drip_server()
    req = %{method: "GET", url: "http://127.0.0.1:#{port}/", headers: [], body: nil}
    assert {:ok, r} = Relay.open(req, ttfb_ms: 2_000)
    assert {:error, :timeout} = Relay.read_body(r, 1_000_000, 300)
  end
end
