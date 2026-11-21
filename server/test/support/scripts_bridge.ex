defmodule Ket.Test.ScriptsBridge do
  @moduledoc """
  Stands in for the bridge (roadmap #47) in runtime tests: serves `GET /bridge/v1/bundle/<key>` with a fixture
  script chosen by the key's `scv_<name>` part, and tells the process registered as `#{inspect(__MODULE__)}` that the
  bundle was fetched (so a test knows the invocation is running inside workerd).
  """
  use Boundary, deps: [], exports: []
  @behaviour Plug

  @scripts %{
    "scv_echo" =>
      "return { result: { ctx: req.ctx, hook: req.hook, inv: req.inv }, effects: [], logs: [] };",
    "scv_throw" => ~s|throw new Error("boom");|,
    "scv_sleep" => "await new Promise((r) => setTimeout(r, 60000)); return {};",
    "scv_loop" => "for (;;) {}",
    "scv_oom" => "const a = []; for (;;) a.push(new Uint8Array(16 << 20).fill(1));"
  }

  def child_spec(sock) do
    File.rm(sock)
    Bandit.child_spec(plug: __MODULE__, ip: {:local, sock}, port: 0, startup_log: false)
  end

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%{method: "GET", path_info: ["bridge", "v1", "bundle", key]} = conn, _) do
    key = URI.decode(key)
    if pid = Process.whereis(__MODULE__), do: send(pid, {:bundle, key})

    case Map.fetch(@scripts, key |> String.split(":") |> hd()) do
      {:ok, body} ->
        main = """
        import { WorkerEntrypoint } from "cloudflare:workers";
        export default class extends WorkerEntrypoint { async invoke(req) { #{body} } }
        """

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          200,
          Jason.encode!(%{mainModule: "main.js", modules: %{"main.js" => main}})
        )

      :error ->
        Plug.Conn.send_resp(conn, 404, "no such version")
    end
  end
end
