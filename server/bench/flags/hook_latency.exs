# flags.evaluate:<key> hook latency (05 §4.4 step 9, 03 §6.2: 20 ms per hook by default, 50 ms per request; #72).
# Measures the Ket side of step 9: Ket.Flags.Eval with the Ket.Scripts.FlagHook function -> Dispatch -> Runtime
# (Finch over a unix socket) -> a stand-in workerd answering at once, so the number is Ket's overhead, not script
# time. Scenarios over a 20-key request: no hook, one hooked flag (decision cache miss: a new user per call), one
# hooked flag (cache hit), five hooked flags (miss), one hooked flag plus a .background observer.
#
# Run only when asked (no CI gate):
#   cd server && MIX_ENV=test mix run bench/flags/hook_latency.exs          (Windows: MIX_ENV=test scripts/dmix run bench/flags/hook_latency.exs)
#   KET_BENCH_CALLS=20000 ...   (default 5_000 per scenario)
# Writes p50/p99/max (us) per scenario to $KET_BENCH_OUT (default tmp/bench/flags_hook.json).
defmodule FlagHookBench.Standin do
  @behaviour Plug
  import Plug.Conn

  def init(o), do: o
  def call(%{method: "GET"} = conn, _), do: send_resp(conn, 200, ~s({"boot":"boot"}))

  def call(conn, _) do
    {:ok, _body, conn} = read_body(conn)
    [hook] = get_req_header(conn, "ket-hook")
    result = if String.starts_with?(hook, "flags.evaluate:"), do: "c"
    send_resp(conn, 200, Jason.encode!(%{result: result, effects: [], logs: []}))
  end
end

alias Ket.Flags.{Eval, Payload}
alias Ket.Scripts.{Bridge, Dispatch, FlagHook, Runtime}

calls = String.to_integer(System.get_env("KET_BENCH_CALLS", "5000"))
out = System.get_env("KET_BENCH_OUT", "tmp/bench/flags_hook.json")

dir = Path.join(System.tmp_dir!(), "ket-bench-fh-#{System.unique_integer([:positive])}")
File.mkdir_p!(dir)
File.chmod!(dir, 0o700)
wd = Path.join(dir, "wd.sock")

{:ok, _} = Runtime.Watchdog.start_link([])
{:ok, _} = Bridge.start_link(sock: Path.join(dir, "bridge.sock"))

{:ok, _} =
  Bandit.start_link(plug: FlagHookBench.Standin, ip: {:local, wd}, port: 0, startup_log: false)

{:ok, _} = Finch.start_link(name: Runtime.Finch, pools: %{default: [size: 16, count: 1]})
:persistent_term.put({Runtime, :max_inflight}, 64)
:ets.insert(:ket_wd_procs, {{:default, 0}, self(), wd, "boot", :ready, 0})
{:ok, _} = Dispatch.start_link(workerd_procs: 1, scripts_max_inflight: 64)

env = Ket.ID.generate("env")

h = fn script ->
  %{
    script: script,
    script_id: "scr_" <> script,
    priority: 0,
    stable: %{
      deployment_id: "dpl_" <> script,
      version_key: "scv_b:" <> script,
      scv_id: "scv_" <> script,
      capabilities: []
    }
  }
end

rows =
  for i <- 1..20 do
    %{
      id: "flg_#{i}",
      key: "f#{i}",
      value_type: "string",
      variants: [
        %{"key" => "a", "value" => "A"},
        %{"key" => "b", "value" => "B"},
        %{"key" => "c", "value" => "C"}
      ],
      salt: "salt#{i}",
      version: 1,
      enabled: true,
      off_variant: "a",
      default_serve: %{"variant" => "b"},
      rules: [],
      targets: %{},
      prerequisites: [],
      hook_enabled: i <= 5,
      locality: "local"
    }
  end

loaded = Eval.load(Payload.build(rows, server: true).payload)
keys = for i <- 1..20, do: "f#{i}"

install = fn hooks ->
  :ok =
    Dispatch.install(env, %{
      version: System.unique_integer([:positive, :monotonic]),
      project_id: "prj_bench",
      org_id: "org_bench",
      hooks: hooks
    })
end

measure = fn name, hooks, user_fun ->
  install.(hooks)
  FlagHook.clear()

  run = fn i ->
    ctx = %{"user" => %{"appId" => user_fun.(i)}}
    t0 = System.monotonic_time(:microsecond)
    Eval.evaluate_all(loaded, ctx, keys: keys, hook: FlagHook.fun(env))
    System.monotonic_time(:microsecond) - t0
  end

  for i <- 1..500, do: run.(-i)
  lat = Enum.sort(for i <- 1..calls, do: run.(i))
  pct = fn p -> Enum.at(lat, min(length(lat) - 1, trunc(length(lat) * p))) end
  IO.puts("#{name}: p50 #{pct.(0.5)} us  p99 #{pct.(0.99)} us  max #{List.last(lat)} us")
  {name, %{"p50" => pct.(0.5), "p99" => pct.(0.99), "max" => List.last(lat)}}
end

one = %{"flags.evaluate:f1" => [h.("s")]}
five = Map.new(1..5, &{"flags.evaluate:f#{&1}", [h.("s")]})

stats =
  Map.new([
    measure.("no_hook", %{}, &"u#{&1}"),
    measure.("one_hook_miss", one, &"u#{&1}"),
    measure.("one_hook_cached", one, fn _ -> "same" end),
    measure.("five_hooks_miss", five, &"u#{&1}"),
    measure.(
      "one_hook_background",
      Map.put(one, "flags.evaluate.background:f1", [h.("obs")]),
      &"u#{&1}"
    )
  ])

IO.puts(
  "budget: 20 ms per hook (family default), 50 ms per request (03 §6.2); Ket's overhead should be well under 1 ms"
)

File.mkdir_p!(Path.dirname(out))
File.write!(out, Jason.encode!(stats))
File.rm_rf(dir)
