defmodule Ket.Scripts.BridgeE2ETest do
  # Real workerd + the real host.js + the real bridge on a unix socket: a script calls bridge ops through the host's
  # Bridge loopback (`env.KET`, what the shim's bridge client uses) and gets the results back.
  # config.get reads the app DB
  use Ket.RepoCase, async: false
  @moduletag :workerd

  alias Ket.Scripts.Bridge
  alias Ket.Scripts.Runtime
  alias Ket.Test.ScriptsBridge

  defmodule Echo do
    @moduledoc false
    def call(call, args), do: {:ok, %{args: args, env_id: call.env_id, inv: call.inv}}
  end

  @script """
  const ops = [{ op: "test.echo", args: { n: 2 } }, { op: "config.get", args: {} }];
  return {
    result: {
      one: await this.env.KET.call(req.inv, {}, "test.echo", { n: 1 }),
      denied: await this.env.KET.call(req.inv, {}, "users.get", { ref: "usr_x" }),
      unknown: await this.env.KET.call(req.inv, {}, "no.such_op", {}),
      batch: await this.env.KET.batch(req.inv, {}, ops),
      bad_name: await this.env.KET.call(req.inv, {}, "Bad Op", {}),
    },
    effects: [],
    logs: [],
  };
  """

  setup do
    dir = Path.join(System.tmp_dir!(), "ket-e2e-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    key = "scv_e2e:000000000001:00000001"
    Application.put_env(:ket, :bridge_ops, %{"test.echo" => {nil, {Echo, :call}}})
    on_exit(fn -> Application.delete_env(:ket, :bridge_ops) end)
    {:ok, boot} = Ket.Config.from_env(env())
    start_supervised!({Runtime, Keyword.put(boot, :runtime_dir, dir)})
    Bridge.put_bundle(key, ScriptsBridge.bundle(@script))
    :ok = wait_ready()
    %{key: key}
  end

  test "a script reaches the ops catalog through workerd and the bridge socket", %{key: key} do
    env_id = Ket.ID.generate("env")

    ctx = %{
      env_id: env_id,
      project_id: Ket.ID.generate("prj"),
      org_id: Ket.ID.generate("org"),
      scv_id: Ket.ID.generate("scv"),
      capabilities: ["kv:read"]
    }

    assert {:ok, %{"result" => r}} =
             Runtime.invoke(key, "test.hook", %{v: 1, env: env_id, ctx: %{}, config: %{v: 1}},
               deadline_ms: 5_000,
               bridge_ctx: ctx
             )

    assert %{"ok" => true, "data" => %{"args" => %{"n" => 1}, "env_id" => ^env_id}} = r["one"]
    assert %{"ok" => false, "error" => %{"code" => "forbidden_capability"}} = r["denied"]
    assert %{"ok" => false, "error" => %{"code" => "not_found"}} = r["unknown"]
    assert %{"ok" => false, "error" => %{"code" => "invalid_input"}} = r["bad_name"]

    assert %{
             "results" => [
               %{"ok" => true, "data" => %{"args" => %{"n" => 2}}},
               %{"ok" => true, "data" => %{"v" => 0, "vars" => %{}, "clients" => []}}
             ]
           } =
             r["batch"]
  end

  test "an invocation without a bridge context gets every call rejected", %{key: key} do
    assert {:ok, %{"result" => r}} =
             Runtime.invoke(key, "test.hook", %{v: 1, env: "env_x", ctx: %{}, config: %{v: 1}},
               deadline_ms: 5_000
             )

    assert %{"ok" => false, "error" => %{"code" => "forbidden_capability"}} = r["one"]
  end

  defp env do
    %{
      "KET_WORKERD_PROCS" => "1",
      "KET_SCRIPTS_SANDBOX_PROCS" => "0",
      "KET_WORKERD_MODE" => "nocgroup"
    }
    |> Map.merge(Map.take(System.get_env(), ["KET_WORKERD_BIN"]))
  end

  defp wait_ready(n \\ 100) do
    cond do
      Runtime.check() == :ok -> :ok
      n == 0 -> flunk("workerd not ready")
      true -> Process.sleep(100) && wait_ready(n - 1)
    end
  end
end
