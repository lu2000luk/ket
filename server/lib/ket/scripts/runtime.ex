defmodule Ket.Scripts.Runtime do
  @moduledoc """
  The workerd process pool of a `scripts` node (03 §3) and its invoke client (03 §4.1).

  Supervision (`rest_for_one`): a Finch instance (one HTTP/1.1 pool per process socket), `Watchdog` (owns the ETS
  tables and kills stuck processes, 03 §3.4) and one `Proc` per workerd process: `:default` gets `workerd_procs`
  (`KET_WORKERD_PROCS`, default 1, OD-74), `:sandbox` gets `scripts_sandbox_procs`.

  ETS: `:ket_wd_procs` `{{pool, n}, pid, sock, boot, status, inflight}`, `:ket_inflight`
  `{inv, {pool, n}, boot, deadline_mono_ms, version_key, :running | :killed | :finished}`, `:ket_wd_quarantine`
  `{version_key, at_ms}`, `:ket_wd_cfg_sent` `{{{pool, n}, env_id}, boot, config_v}` (the config a process last got
  in full, 03 §4.3). A returned invocation stays `:finished` until `deadline + tail_ms/0` (03 §5.3 tail: a sync
  hook's floating bridge calls and `invocation.complete`), then `Watchdog` sweeps it; a killed one is dropped at once.

  Quarantine is node-local here: a quarantined version is refused without being dispatched until `release/1`.
  Roadmap #52 (deployments) attaches to `[:ket, :scripts, :quarantine]` to auto-pause the deployment (03 §3.4).

  Telemetry: `[:ket, :scripts, :invoke, :start | :stop | :exception]` (meta `pool, version_key, hook, status`),
  `[:ket, :scripts, :proc, :ready]` (`boot_ms`; `pool, n, boot`), `[:ket, :scripts, :proc, :down]` (`pool, n,
  boot, reason, restart_in_ms`), `[:ket, :scripts, :watchdog, :kill]` (`invocations`; `pool, n, boot,
  version_keys`), `[:ket, :scripts, :quarantine]` (`points`; `version_key`).
  """
  use Supervisor

  alias Ket.Error
  alias Ket.Scripts.{Bridge, Build}
  alias Ket.Scripts.Dispatch.Breaker
  alias Ket.Scripts.Runtime.{Cgroup, Proc, Router, Watchdog}

  require Logger

  @procs :ket_wd_procs
  @inflight :ket_inflight
  @quarantine :ket_wd_quarantine
  @tail_ms 5_000
  # Finch backstop past the deadline; the host answers 504 at the deadline and the watchdog kills a stuck process
  @slack_ms 5_000
  @max_body 256 * 1024
  # the workerd the image ships is the one runtime/host tests against (03 §15.2: `ket dev` runs the same version)
  @host_pkg Path.expand("../../../../runtime/host/package.json", __DIR__)
  @external_resource @host_pkg
  @workerd_version @host_pkg
                   |> File.read!()
                   |> Jason.decode!()
                   |> get_in(["devDependencies", "workerd"])

  @doc "Whether the `scripts` role starts the runtime (`config :ket, start_runtime: false` turns it off, as in tests)."
  def enabled?, do: Application.get_env(:ket, :start_runtime, true)

  @doc """
  Starts the runtime. `boot` is the `Ket.Config` keyword list (`workerd_*`, `scripts_*` keys); `:runtime_dir` (sockets,
  rendered configs) defaults to a per-OS-process directory under the system temp dir.
  """
  def start_link(boot), do: Supervisor.start_link(__MODULE__, boot, name: __MODULE__)

  @impl true
  def init(boot) do
    dir = runtime_dir(boot[:runtime_dir])
    max_inflight = Keyword.fetch!(boot, :scripts_max_inflight)
    :persistent_term.put({__MODULE__, :max_inflight}, max_inflight)

    proc_opts = [
      dir: dir,
      bin: Keyword.fetch!(boot, :workerd_bin),
      bridge_sock: Path.join(dir, "bridge.sock"),
      cgroup: cgroup(boot)
    ]

    procs =
      for {pool, count} <- [
            default: Keyword.fetch!(boot, :workerd_procs),
            sandbox: Keyword.fetch!(boot, :scripts_sandbox_procs)
          ],
          n <- 0..(count - 1)//1 do
        Supervisor.child_spec({Proc, [pool: pool, n: n] ++ proc_opts}, id: {pool, n})
      end

    Supervisor.init(
      [
        # headroom over max in-flight so health pings never wait for a pool slot (a wait would look like a hang)
        {Finch,
         name: Ket.Scripts.Runtime.Finch, pools: %{default: [size: max_inflight + 4, count: 1]}},
        Watchdog,
        # workerd processes, in-flight calls and open breakers for /metrics and the KRM self-report (26 §10.3)
        {:telemetry_poller,
         name: :ket_workerd_poller, period: 10_000, measurements: [{__MODULE__, :emit_stats, []}]},
        # the host calls back into Ket here (03 §5): up before any workerd process
        {Bridge, sock: proc_opts[:bridge_sock]},
        %{
          id: :procs,
          type: :supervisor,
          start: {Supervisor, :start_link, [procs, [strategy: :one_for_one]]}
        }
      ],
      strategy: :rest_for_one
    )
  end

  # sockets and configs live here: a fresh private dir, or an explicit one that only this user can write
  # a random private dir under System.tmp_dir!/0, checked by safe_path!/1
  # sobelow_skip ["Traversal.FileModule"]
  defp runtime_dir(nil) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "ket-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
      )

    safe_path!(dir)
    :ok = File.mkdir(dir)
    File.chmod!(dir, 0o700)
    dir
  end

  # the operator-configured runtime dir, checked by safe_path!/1 and for ownership
  # sobelow_skip ["Traversal.FileModule"]
  defp runtime_dir(dir) do
    safe_path!(dir)
    File.mkdir_p!(dir)
    %{uid: uid, mode: mode} = File.stat!(dir)
    {me, _} = System.cmd("id", ["-u"])

    if Integer.to_string(uid) != String.trim(me) or Bitwise.band(mode, 0o022) != 0,
      do: raise("runtime_dir #{dir} must be owned by this user and not group/world-writable")

    dir
  end

  # the path is rendered into the workerd capnp config
  defp safe_path!(dir) do
    unless dir =~ ~r/^[\w\/.\-]+$/,
      do: raise("runtime_dir #{inspect(dir)} has unsupported characters")
  end

  defp cgroup(boot) do
    with :process <- Keyword.fetch!(boot, :workerd_mode),
         :ok <- Cgroup.delegate() do
      %{
        memory_max: Keyword.fetch!(boot, :workerd_memory_max),
        memory_oom_group: true,
        cpu_max: {200_000, 100_000},
        pids_max: 64
      }
    else
      :nocgroup ->
        Logger.warning("workerd runs without cgroup limits (KET_WORKERD_MODE=nocgroup)")
        nil

      {:error, reason} ->
        Logger.warning(
          "workerd runs WITHOUT cgroup limits: cannot delegate a cgroup v2 subtree (#{reason}). " <>
            "Run as root with --cgroupns=private --cap-add SYS_ADMIN, or set KET_WORKERD_MODE=nocgroup " <>
            "to run unlimited on purpose and silence this (README: Resource limits for scripts)"
        )

        nil
    end
  end

  @doc """
  Invokes `hook` of `version_key` (`scv_<id>:<sha12>:<env8>`) with `body` (`%{v, env, ctx, config}`, 03 §4.1).

  Opts: `:deadline_ms` (required), `:pool` (default `:default`), `:inv` (the invocation id, default a new
  `inv_` id), `:request_id`, `:bridge_ctx` (the bridge context of the
  invocation, see `Ket.Scripts.Bridge`; without it every bridge call of the invocation is rejected), and the
  `:config` (the env's `Ket.ConfigVars.snapshot/1`: sent as `body.config` in full the first time the picked process
  gets this env's `v` since it booted, as `{v}` after that; 03 §4.3), and the
  `ctx.invocation.idempotencyKey` that must stay stable across retries (03 §16): `:idempotency_key` verbatim (job id,
  schedule key) or `:trigger_id` (the event uuid) with `:deployment_id`, hashed as `sha256(hook ‖ trigger_id ‖ dpl)`
  (`idempotency_key/3`). Without either the shim falls back to the invocation id. Returns the decoded 200 response
  (`result`, `effects`, `logs`, ... or `error` when the handler threw) or a `%Ket.Error{}` with code
  `script_quarantined`, `script_unavailable` (no ready process), `script_rejected` (every candidate at max
  in-flight), `script_killed` (watchdog), `script_crashed` (the process died mid-call), `script_timeout`,
  `script_load_error` (422), `script_overloaded` (503), `script_host_error` or `invalid_input` (body over 256 KB, or
  `:max_body` bytes: the render worker sends results up to 16 MiB).
  """
  @spec invoke(String.t(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def invoke(version_key, hook, body, opts) do
    deadline_ms = Keyword.fetch!(opts, :deadline_ms)
    meta = %{pool: Keyword.get(opts, :pool, :default), version_key: version_key, hook: hook}

    :telemetry.span([:ket, :scripts, :invoke], meta, fn ->
      res = dispatch(meta, body, deadline_ms, opts)
      {res, Map.put(meta, :status, status(res))}
    end)
  end

  defp dispatch(%{pool: pool, version_key: key, hook: hook}, body, deadline_ms, opts) do
    request_id = opts[:request_id]

    pick = fn -> Router.pick(pool, key, :persistent_term.get({__MODULE__, :max_inflight})) end

    with :ok <- not_quarantined(key),
         # 13 §15.1 `script.isolate`: the process pick and its in-flight slot
         {:ok, id, sock, boot} <- Ket.Trace.span("script.isolate", pick),
         {:ok, json} <-
           picked(
             encode(with_config(body, id, boot, opts[:config]), opts[:max_body] || @max_body),
             id
           ) do
      inv = opts[:inv] || Ket.ID.generate("inv")

      headers =
        [
          {"content-type", "application/json"},
          {"ket-invocation", inv},
          {"ket-deadline-ms", Integer.to_string(deadline_ms)},
          {"ket-version-key", key},
          {"ket-hook", hook}
        ] ++
          if(request_id, do: [{"x-request-id", request_id}], else: []) ++
          traceparent_header() ++
          idempotency_header(hook, opts)

      # everything after Router.pick sits in the try, so a raise (e.g. a malformed bridge context) frees the slot
      try do
        # the bridge decides what this invocation may do from its context (Ket.Scripts.Bridge)
        if ctx = opts[:bridge_ctx], do: Bridge.put_context(inv, ctx)
        :ets.insert(@inflight, {inv, id, boot, now_ms() + deadline_ms, key, :running})

        res =
          Ket.Trace.span("script.invoke", fn ->
            at = Ket.Trace.offset()

            sock
            |> Proc.request(:post, "/invoke", headers, json, deadline_ms + @slack_ms)
            |> reply(inv, id, key, boot)
            |> scrub(inv)
            |> with_proc(id)
            |> trace_spans(at)
          end)

        finish(inv, res)
        res
      catch
        kind, reason ->
          :ets.delete(@inflight, inv)
          :erlang.raise(kind, reason, __STACKTRACE__)
      after
        :ets.update_counter(@procs, id, {6, -1})
      end
    end
  end

  defp traceparent_header do
    case Ket.Trace.traceparent() do
      nil -> []
      tp -> [{"traceparent", tp}]
    end
  end

  # 13 §15.1, §23: the shim's spans (bridge ops and the script's own `utils.trace` spans, µs offsets from the
  # invocation start) become children of `script.invoke`; log lines are its events when `capture.script_logs` is on
  defp trace_spans({:ok, resp} = res, at) when is_integer(at) do
    if resp["cold"] == true, do: Ket.Trace.set(%{"ket.script.cold" => true})

    for s <- List.wrap(resp["spans"]),
        is_map(s),
        is_integer(s["start_offset_us"]),
        is_integer(s["dur_us"]) do
      start = at + s["start_offset_us"] * 1000

      Ket.Trace.record(span_name(s), start, start + s["dur_us"] * 1000, span_attrs(s),
        events: span_events(s, start)
      )
    end

    if Ket.Trace.capture?("script_logs") do
      for l <- resp |> Map.get("logs", []) |> List.wrap() |> Enum.take(16),
          is_map(l),
          do: Ket.Trace.event("log", %{"log.level" => l["lvl"], "log.message" => l["msg"]})
    end

    res
  end

  defp trace_spans(res, _at), do: res

  defp span_name(%{"kind" => "user", "op" => name}), do: to_string(name)
  defp span_name(%{"op" => op}), do: "bridge " <> to_string(op)

  defp span_attrs(s) do
    attrs = if is_map(s["attrs"]), do: s["attrs"], else: %{}
    attrs = if s["kind"] == "user", do: attrs, else: Map.put(attrs, "ket.bridge.op", s["op"])

    if s["status"] in [nil, "ok"],
      do: attrs,
      else: Map.put(attrs, "error", to_string(s["status"]))
  end

  defp span_events(%{"events" => evs}, start) when is_list(evs) do
    for e <- Enum.take(evs, 16),
        is_map(e),
        is_integer(e["offset_us"] || 0),
        do: %{
          name: to_string(e["name"]),
          at: start + (e["offset_us"] || 0) * 1000,
          attrs: if(is_map(e["attrs"]), do: e["attrs"], else: %{})
        }
  end

  defp span_events(_, _start), do: []

  # a body that cannot be sent gives the picked process's slot back
  defp picked({:ok, _} = ok, _id), do: ok

  defp picked(error, id) do
    :ets.update_counter(@procs, id, {6, -1})
    error
  end

  @doc """
  `body` with the `config` the picked process `id` (booted as `boot`) needs (03 §4.3): `cfg` in full the first time
  it gets this env's `cfg.v`, `%{v: v}` after that; `body` unchanged without `cfg`.
  """
  def with_config(body, _id, _boot, nil), do: body

  def with_config(body, id, boot, %{v: v} = cfg) do
    row = {id, body[:env] || body["env"]}

    case :ets.lookup(:ket_wd_cfg_sent, row) do
      [{_, ^boot, ^v}] ->
        Map.put(body, :config, %{v: v})

      _ ->
        :ets.insert(:ket_wd_cfg_sent, {row, boot, v})
        Map.put(body, :config, cfg)
    end
  end

  # 03 §14.1 script_invocations.proc: which process of its pool answered
  defp with_proc({:ok, map}, {_pool, n}), do: {:ok, Map.put_new(map, "proc", n)}
  defp with_proc(other, _id), do: other

  @doc "The stable idempotency key of a triggered hook: `sha256(hook ‖ trigger_id ‖ dpl)`, hex (03 §16)."
  @spec idempotency_key(String.t(), String.t(), String.t()) :: String.t()
  def idempotency_key(hook, trigger_id, dpl),
    do: :crypto.hash(:sha256, [hook, 0, trigger_id, 0, dpl]) |> Base.encode16(case: :lower)

  # the hook is part of the hash, so a hook and its .background twin never share a key
  defp idempotency_header(hook, opts) do
    cond do
      k = opts[:idempotency_key] ->
        [{"ket-idempotency-key", k}]

      t = opts[:trigger_id] ->
        [{"ket-idempotency-key", idempotency_key(hook, t, opts[:deployment_id] || "")}]

      true ->
        []
    end
  end

  # running -> finished keeps the row for the tail, but only after a 200 reply; a timed-out, crashed or killed
  # invocation gets none, so missing its deadline never widens its bridge authority
  defp finish(inv, {:error, _}), do: :ets.delete(@inflight, inv)

  defp finish(inv, {:ok, _}) do
    ms = [
      {{inv, :"$1", :"$2", :"$3", :"$4", :running}, [],
       [{{inv, :"$1", :"$2", :"$3", :"$4", :finished}}]}
    ]

    if :ets.select_replace(@inflight, ms) == 0, do: :ets.delete(@inflight, inv)
  end

  # 03 §11: the invocation's logs, error and would_do never carry a secret value the bridge gave it
  defp scrub({:ok, resp}, inv) do
    case Map.take(resp, ["logs", "error", "would_do"]) do
      parts when map_size(parts) == 0 -> {:ok, resp}
      parts -> {:ok, Map.merge(resp, Bridge.scrub(inv, parts))}
    end
  end

  defp scrub(other, _inv), do: other

  defp not_quarantined(key) do
    if :ets.member(@quarantine, key),
      do: {:error, Error.new(:script_quarantined, "version is quarantined after repeated kills")},
      else: :ok
  end

  defp encode(body, max) do
    case Jason.encode(body) do
      {:ok, json} when byte_size(json) <= max -> {:ok, json}
      {:ok, _} -> {:error, Error.new(:invalid_input, "invoke body is over #{div(max, 1024)} KB")}
      {:error, _} -> {:error, Error.new(:invalid_input, "invoke body is not JSON-encodable")}
    end
  end

  defp reply({:ok, %{status: 200, body: b}}, _, _, _, _) do
    case Jason.decode(b) do
      {:ok, map} when is_map(map) -> {:ok, map}
      _ -> {:error, Error.new(:script_host_error, "host answered invalid JSON")}
    end
  end

  defp reply({:ok, %{status: 422}}, _, _, _, _),
    do: {:error, Error.new(:script_load_error, "version could not be loaded")}

  defp reply({:ok, %{status: 503}}, _, _, _, _),
    do: {:error, Error.new(:script_overloaded, "workerd process is overloaded")}

  defp reply({:ok, %{status: 504}}, _, _, _, _),
    do: {:error, Error.new(:script_timeout, "deadline exceeded")}

  defp reply({:ok, %{status: s}}, _, _, _, _),
    do: {:error, Error.new(:script_host_error, "host answered #{s}")}

  defp reply({:error, e}, inv, id, key, boot) do
    killed? = match?([{_, _, _, _, _, :killed}], :ets.lookup(@inflight, inv))
    reason = Map.get(e, :reason)

    cond do
      killed? ->
        {:error, Error.new(:script_killed, "killed by the watchdog")}

      reason == :too_large ->
        {:error, Error.new(:script_host_error, "host response is over 8 MiB")}

      reason in [:closed, :econnreset, :epipe] ->
        # the process died under this call (OOM, crash). Blame only a version that was alone in flight on this
        # lifetime; with co-located versions the culprit is unknown (shortcut: a sibling that already finished its
        # reply is not seen, so a late survivor can be blamed alone).
        if sole_version?(id, boot, key), do: Watchdog.suspect(key, boot)
        {:error, Error.new(:script_crashed, "workerd process exited during the call")}

      reason == :timeout ->
        {:error, Error.new(:script_timeout, "no answer from workerd")}

      true ->
        {:error, Error.new(:script_unavailable, "workerd process unreachable")}
    end
  end

  defp sole_version?(id, boot, key) do
    keys = :ets.select(@inflight, [{{:_, id, boot, :_, :"$1", :running}, [], [:"$1"]}])
    Enum.uniq(keys) == [key]
  end

  defp status({:ok, _}), do: :ok
  defp status({:error, %Error{code: code}}), do: code

  @manifest_ms 2_000

  @doc """
  Extracts the manifest of a version (03 §9.2 step 7): serves `bundle` under the env-less `key` (`scv_<id>:<sha12>`),
  then `POST /manifest` on a `:sandbox` process (a `:default` one when the sandbox pool has none ready). Module
  evaluation runs the registrations; the load has a 2 s limit, enforced by the watchdog like an invocation (a
  module-scope loop kills that sandbox process, never a production one). Returns the decoded manifest or
  `script_load_error` (the module threw while loading; `message` from the host), `script_timeout`,
  `script_killed`, `script_unavailable`.
  """
  @spec manifest(String.t(), map()) :: {:ok, map()} | {:error, Error.t()}
  def manifest(key, bundle) do
    Bridge.put_bundle(key, bundle)
    max = :persistent_term.get({__MODULE__, :max_inflight})
    pool = if Router.ranked(:sandbox, key) == [], do: :default, else: :sandbox

    with {:ok, id, sock, boot} <- Router.pick(pool, key, max) do
      inv = Ket.ID.generate("inv")
      :ets.insert(@inflight, {inv, id, boot, now_ms() + @manifest_ms, key, :running})

      try do
        sock
        |> Proc.request(:post, "/manifest", [{"ket-version-key", key}], "", @manifest_ms + 500)
        |> manifest_reply(inv)
      after
        :ets.delete(@inflight, inv)
        :ets.update_counter(@procs, id, {6, -1})
        Bridge.drop_bundle(key)
      end
    end
  end

  defp manifest_reply({:ok, %{status: 200, body: b}}, _inv) do
    case Jason.decode(b) do
      {:ok, %{} = m} -> {:ok, m}
      _ -> {:error, Error.new(:script_host_error, "host answered an invalid manifest")}
    end
  end

  defp manifest_reply({:ok, %{status: s, body: b}}, _inv) when s in [422, 500] do
    msg =
      case Jason.decode(b) do
        {:ok, %{"error" => %{"message" => m}}} when is_binary(m) -> m
        _ -> "module evaluation failed"
      end

    {:error, Error.new(:script_load_error, msg)}
  end

  defp manifest_reply({:ok, %{status: s}}, _inv),
    do: {:error, Error.new(:script_host_error, "host answered #{s}")}

  defp manifest_reply({:error, e}, inv) do
    cond do
      match?([{_, _, _, _, _, :killed}], :ets.lookup(@inflight, inv)) ->
        {:error, Error.new(:script_killed, "module evaluation was killed by the watchdog")}

      Map.get(e, :reason) == :timeout ->
        {:error, Error.new(:script_timeout, "module evaluation exceeded #{@manifest_ms} ms")}

      true ->
        {:error, Error.new(:script_unavailable, "workerd process unreachable")}
    end
  end

  @doc """
  Prewarms `version_keys` (03 §3.3): `POST /prewarm` on the top two `:default` processes of each key's rendezvous
  order, in parallel, bounded by `timeout_ms`. Returns `%{key => :ok | {:error, reason}}`.
  """
  @spec prewarm([String.t()], pos_integer()) :: %{String.t() => :ok | {:error, term()}}
  def prewarm(version_keys, timeout_ms \\ 5_000) do
    for key <- version_keys,
        {_, _, sock, _, _, _} <- Enum.take(Router.ranked(:default, key), 2) do
      {key, sock}
    end
    |> Task.async_stream(
      fn {key, sock} ->
        case Proc.request(sock, :post, "/prewarm", [{"ket-version-key", key}], "", timeout_ms) do
          {:ok, %{status: 204}} -> {key, :ok}
          {:ok, %{status: s}} -> {key, {:error, s}}
          {:error, e} -> {key, {:error, Map.get(e, :reason, e)}}
        end
      end,
      timeout: timeout_ms + 500,
      on_timeout: :kill_task
    )
    |> Enum.reduce(Map.new(version_keys, &{&1, :ok}), fn
      {:ok, {key, {:error, _} = e}}, acc -> Map.put(acc, key, e)
      {:ok, _}, acc -> acc
      {:exit, _}, acc -> acc
    end)
  end

  @doc "Readiness (01 §12): `:ok` when at least one `:default` process is ready."
  @spec check() :: :ok | {:error, :no_ready_workerd}
  def check do
    if :ets.match(@procs, {{:default, :_}, :_, :_, :_, :ready, :_}) == [],
      do: {:error, :no_ready_workerd},
      else: :ok
  end

  @doc "Free in-flight slots and capacity (`ready processes × max_inflight`) of `pool` (03 §6.3 load shedding)."
  @spec headroom(atom()) :: {integer(), non_neg_integer()}
  def headroom(pool) do
    used = :ets.select(@procs, [{{{pool, :_}, :_, :_, :_, :ready, :"$1"}, [], [:"$1"]}])
    cap = length(used) * :persistent_term.get({__MODULE__, :max_inflight}, 0)
    {cap - Enum.sum(used), cap}
  end

  @doc "Ready processes of `pool` on this node (0 when the runtime is not running here)."
  @spec ready(atom()) :: non_neg_integer()
  def ready(pool) do
    if :ets.whereis(@procs) == :undefined,
      do: 0,
      else: length(:ets.select(@procs, [{{{pool, :_}, :_, :_, :_, :ready, :_}, [], [true]}]))
  end

  @doc "Quarantined version keys with the time (Unix ms) they were quarantined."
  @spec quarantined() :: [{String.t(), integer()}]
  def quarantined, do: :ets.tab2list(@quarantine)

  @doc "Lifts the quarantine of `version_key` and forgets its suspicion points."
  @spec release(String.t()) :: :ok
  def release(version_key) do
    :ets.delete(@quarantine, version_key)
    Watchdog.forget(version_key)
  end

  @doc "How long past its deadline a returned invocation's bridge calls are still accepted (03 §5.3)."
  def tail_ms, do: @tail_ms

  @doc """
  What a local runtime must match (03 §15.2, `GET .../scripts/runtime`): the workerd version, the host's
  compatibility date and the vendored script API versions, newest first.
  """
  @spec info() :: %{
          workerd_version: String.t(),
          compat_date: String.t(),
          api_versions: [String.t()]
        }
  def info,
    do: %{
      workerd_version: @workerd_version,
      compat_date: Proc.compat_date(),
      api_versions: Build.api_versions()
    }

  @doc false
  def now_ms, do: System.monotonic_time(:millisecond)

  @doc false
  # poller measurement: processes and in-flight calls per pool and state (zeros included, so a state that emptied
  # does not keep its last count), and the open circuit breakers of this node
  def emit_stats do
    rows =
      :ets.select(@procs, [
        {{{:"$1", :_}, :_, :_, :_, :"$2", :"$3"}, [], [{{:"$1", :"$2", :"$3"}}]}
      ])

    for pool <- rows |> Enum.map(&elem(&1, 0)) |> Enum.uniq(),
        state <- [:starting, :ready, :dead] do
      here = for {^pool, ^state, inflight} <- rows, do: inflight

      :telemetry.execute(
        [:ket, :workerd, :procs],
        %{count: length(here), inflight: Enum.sum(here)},
        %{pool: pool, state: state}
      )
    end

    :telemetry.execute([:ket, :scripts, :breakers], %{open: Breaker.open_count()}, %{})
    :ok
  rescue
    ArgumentError -> :ok
  end
end
