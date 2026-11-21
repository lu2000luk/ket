defmodule Ket.Test.ScriptsBridge do
  @moduledoc """
  Bundle source for runtime tests (`config :ket, Ket.Scripts.Bridge, bundle_source: #{inspect(__MODULE__)}`): serves a
  fixture script chosen by the version key's `scv_<name>` part.
  """
  use Boundary, deps: [], exports: []

  @scripts %{
    "scv_echo" =>
      "return { result: { ctx: req.ctx, hook: req.hook, inv: req.inv, idem: req.idempotencyKey }, effects: [], logs: [] };",
    "scv_throw" => ~s|throw new Error("boom");|,
    "scv_sleep" => "await new Promise((r) => setTimeout(r, 60000)); return {};",
    "scv_loop" => "for (;;) {}",
    "scv_oom" => "const a = []; for (;;) a.push(new Uint8Array(16 << 20).fill(1));"
  }

  @doc "A bundle whose `invoke(req)` runs `body` (`this.env.KET` is the host Bridge loopback)."
  def bundle(body) do
    main = """
    import { WorkerEntrypoint } from "cloudflare:workers";
    export default class extends WorkerEntrypoint { async invoke(req) { #{body} } }
    """

    %{mainModule: "main.js", modules: %{"main.js" => main}}
  end

  def fetch(key) do
    case Map.fetch(@scripts, key |> String.split(":") |> hd()) do
      {:ok, body} -> {:ok, bundle(body)}
      :error -> :error
    end
  end
end
