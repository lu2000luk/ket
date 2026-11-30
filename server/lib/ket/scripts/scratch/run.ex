defmodule Ket.Scripts.Scratch.Run do
  @moduledoc """
  One scratch run (03 §22), on the `scripts` node that invokes it: a task bundles and invokes the source, this
  process buffers the events (`%{id, event, ts, data}`, ids from 1) for subscribers and pollers, then stays 10 min
  for reconnects (`Last-Event-ID`) and stops. Members of the pg groups `{:ket_scratch_run, id}` (until it stops) and
  `{:ket_scratch_owner, owner}` (until `done`, the per-caller concurrency limit).

  Events: `log` (`level`, `message`, `attrs`, `at`: console.* and the shim's log lines, streamed by the shim's
  `log.flush` calls as they happen), `call` (`op`, `args` redacted and cut to 1 KB, `status`, `us`), `result`
  (`value`, ≤ 1 MiB of JSON), `error` (`name`, `message`, `stack`, `diagnostics` of a failed build) and `done`
  (`status` ok | error | timeout | killed | cancelled | build_failed, `wall_ms`, `build_ms`, `cpu_ms`,
  `bridge_calls`, `dropped`). At most 2,000 log and call events are kept; later ones are counted in `dropped`.
  """
  use GenServer, restart: :temporary

  alias Ket.Cluster
  alias Ket.Scripts.{Bridge, Build, Runtime, Scratch}
  alias Ket.Scripts.Observe.Redact
  alias Ket.Scripts.Runtime.Router

  require Logger

  @keep_ms 600_000
  @max_events 2_000
  @max_result 1_048_576
  @max_line 8_192
  # log.flush calls count too: up to 256 lines a run, each flushed with whatever else is queued in its turn
  @limits %{bridge_calls: 1_500, net_fetch: 20, appdb_query: 50, response_bytes: 8_388_608}

  def start_link(args), do: GenServer.start_link(__MODULE__, args)

  @impl true
  def init(args) do
    :ok = Cluster.join_group({:ket_scratch_run, args.run_id})
    :ok = Cluster.join_group({:ket_scratch_owner, args.owner})
    me = self()
    task = Task.Supervisor.async_nolink(Ket.Scripts.Scratch.Tasks, fn -> execute(me, args) end)

    {:ok,
     %{
       run_id: args.run_id,
       owner: args.owner,
       env_id: args.target.env_id,
       task: task.ref,
       seq: 0,
       events: [],
       kept: 0,
       dropped: 0,
       live_logs: 0,
       subs: %{},
       status: nil,
       cancelled: false,
       t0: System.monotonic_time(:millisecond),
       t0_us: System.monotonic_time(:microsecond),
       epoch0: System.os_time(:millisecond)
     }}
  end

  # --- calls ------------------------------------------------------------------------------------------------------

  @impl true
  def handle_call(
        {:events, owner, env_id, _after, _limit, _sub},
        _from,
        %{owner: o, env_id: e} = st
      )
      when owner != o or env_id != e,
      do: {:reply, Scratch.not_found(), st}

  def handle_call({:events, _owner, _env, after_id, limit, sub}, _from, st) do
    evs = st.events |> Enum.reverse() |> Enum.filter(&(&1.id > after_id))
    evs = if is_integer(limit), do: Enum.take(evs, limit), else: evs

    st =
      if is_pid(sub) and st.status == nil and not Map.has_key?(st.subs, sub),
        do: %{st | subs: Map.put(st.subs, sub, Process.monitor(sub))},
        else: st

    {:reply, {:ok, info(st, evs, after_id)}, st}
  end

  def handle_call({:cancel, owner, env_id}, _from, %{owner: o, env_id: e} = st)
      when owner != o or env_id != e,
      do: {:reply, Scratch.not_found(), st}

  def handle_call({:cancel, _owner, _env}, _from, %{status: nil} = st) do
    expire(st.run_id)
    st = finish(%{st | cancelled: true}, "cancelled", %{})
    {:reply, {:ok, info(st, [], st.seq)}, st}
  end

  def handle_call({:cancel, _owner, _env}, _from, st),
    do: {:reply, {:ok, info(st, [], st.seq)}, st}

  # the task asks before it invokes: a run cancelled while it was bundling never starts
  def handle_call(:may_invoke, _from, st), do: {:reply, st.status == nil, st}

  defp info(st, evs, after_id) do
    %{
      run_id: st.run_id,
      status: st.status || "running",
      done: st.status != nil,
      events: evs,
      next: if(evs == [], do: after_id, else: List.last(evs).id)
    }
  end

  # --- what the bridge reports while the run is in flight ----------------------------------------------------------

  @impl true
  def handle_info({:ket_scratch, run, {:logs, lines, errors}}, %{run_id: run} = st) do
    st = Enum.reduce(List.wrap(lines), st, &log_event(&2, &1))

    st =
      Enum.reduce(List.wrap(errors), st, fn e, st ->
        log_event(st, %{"lvl" => "error", "msg" => "late error #{e["name"]}: #{e["message"]}"})
      end)

    {:noreply, %{st | live_logs: st.live_logs + length(List.wrap(lines))}}
  end

  def handle_info({:ket_scratch, run, {:call, c}}, %{run_id: run} = st) do
    # a cancelled run's invocation may only just have registered: end its authority again
    if st.cancelled, do: expire(run)
    {:noreply, emit(st, "call", c)}
  end

  def handle_info({ref, result}, %{task: ref} = st) do
    Process.demonitor(ref, [:flush])
    {:noreply, if(st.status == nil, do: complete(st, result), else: st)}
  end

  def handle_info({:DOWN, ref, :process, _, reason}, %{task: ref} = st) do
    Logger.error("scratch run #{st.run_id} crashed: #{inspect(reason, limit: 5)}")

    st =
      if st.status == nil,
        do:
          st
          |> emit("error", %{name: "InternalError", message: "the scratch run failed"})
          |> finish("error", %{}),
        else: st

    {:noreply, st}
  end

  def handle_info({:DOWN, _ref, :process, pid, _}, st),
    do: {:noreply, %{st | subs: Map.delete(st.subs, pid)}}

  def handle_info(:expire, st), do: {:stop, :normal, st}
  def handle_info(_msg, st), do: {:noreply, st}

  # --- the outcome -------------------------------------------------------------------------------------------------

  defp complete(st, {:build_failed, diags, build_ms}) do
    st
    |> emit("error", %{
      name: "BuildError",
      message: diags |> Enum.map(& &1["message"]) |> Enum.take(3) |> Enum.join("; "),
      diagnostics: Enum.take(diags, 50)
    })
    |> finish("build_failed", %{build_ms: build_ms})
  end

  defp complete(st, :cancelled), do: st

  defp complete(st, {{:error, %Ket.Error{code: code, message: m}}, timing}) do
    status =
      case code do
        :script_timeout -> "timeout"
        :script_killed -> "killed"
        _ -> "error"
      end

    st
    |> emit("error", %{name: Atom.to_string(code), message: m})
    |> finish(status, timing)
  end

  defp complete(st, {{:ok, resp}, timing}) do
    # lines the shim's live flushes did not deliver (a failed flush) come from the response
    st =
      resp
      |> Map.get("logs")
      |> List.wrap()
      |> Enum.drop(st.live_logs)
      |> Enum.reduce(st, &log_event(&2, &1))

    timing =
      Map.merge(timing, %{cpu_ms: resp["cpu_ms"], bridge_calls: get_in(resp, ["bridge", "calls"])})

    case resp do
      %{"error" => %{} = e} ->
        st
        |> emit("error", %{
          name: to_string(e["name"]),
          message: e["message"] |> to_string() |> Redact.scrub(),
          stack: e["stack"]
        })
        |> finish("error", timing)

      _ ->
        value = resp["result"]

        case Jason.encode(value) do
          {:ok, json} when byte_size(json) <= @max_result ->
            st |> emit("result", %{value: value}) |> finish("ok", timing)

          {:ok, _} ->
            st
            |> emit("error", %{
              name: "ResultTooLarge",
              message: "the result is over 1 MiB of JSON"
            })
            |> finish("error", timing)

          {:error, _} ->
            st
            |> emit("error", %{name: "InvalidResult", message: "the result is not JSON"})
            |> finish("error", timing)
        end
    end
  end

  defp finish(st, status, timing) do
    data =
      Map.merge(
        %{
          status: status,
          wall_ms: System.monotonic_time(:millisecond) - st.t0,
          build_ms: nil,
          cpu_ms: nil,
          bridge_calls: nil
        },
        timing
      )
      |> Map.put(:dropped, st.dropped)

    st = emit(%{st | status: status}, "done", data)
    :telemetry.execute([:ket, :scripts, :scratch, :run], %{count: 1}, %{outcome: status})
    Cluster.leave_group({:ket_scratch_owner, st.owner})
    for {_pid, ref} <- st.subs, do: Process.demonitor(ref, [:flush])
    Process.send_after(self(), :expire, @keep_ms)
    %{st | subs: %{}}
  end

  defp log_event(st, line) when is_map(line) do
    msg =
      line["msg"]
      |> to_string()
      |> Redact.scrub()
      |> String.slice(0, @max_line)

    data = %{level: to_string(line["lvl"] || "info"), message: msg, at: line["ts"]}

    emit(
      st,
      "log",
      if(line["attrs"] == nil, do: data, else: Map.put(data, :attrs, scrub_attrs(line["attrs"]))),
      logged_at(st, line["ts"])
    )
  end

  defp log_event(st, _line), do: st

  # attrs are scrubbed like the message (and like Observe stores them): as JSON text, read back as a value
  defp scrub_attrs(attrs) do
    with {:ok, json} <- Jason.encode(attrs),
         scrubbed = Redact.scrub(json),
         {:ok, v} <- Jason.decode(scrubbed) do
      v
    else
      _ -> nil
    end
  end

  # a log line is stamped when the script logged it (the shim's Unix ms), not when its batch was flushed
  defp logged_at(st, ts) when is_number(ts), do: max(0, round((ts - st.epoch0) * 1000))
  defp logged_at(_st, _ts), do: nil

  defp emit(st, type, data, t_us \\ nil)

  defp emit(%{kept: kept} = st, type, _data, _t_us)
       when type in ["log", "call"] and kept >= @max_events,
       do: %{st | dropped: st.dropped + 1}

  defp emit(st, type, data, t_us) do
    ev = %{
      id: st.seq + 1,
      event: type,
      ts: System.os_time(:millisecond),
      t_us: t_us || System.monotonic_time(:microsecond) - st.t0_us,
      data: data
    }

    for pid <- Map.keys(st.subs), do: send(pid, {:ket_scratch_event, st.run_id, ev})
    %{st | seq: ev.id, events: [ev | st.events], kept: st.kept + 1}
  end

  # the in-flight row's deadline in the past: every bridge call is refused from now on, and the watchdog kills the
  # process when the isolate does not yield (03 §3.4)
  defp expire(inv) do
    if :ets.whereis(:ket_inflight) != :undefined,
      do: :ets.update_element(:ket_inflight, inv, {4, Runtime.now_ms() - 1})
  end

  # --- the task ---------------------------------------------------------------------------------------------------

  @doc false
  def execute(run, args) do
    bundler = Application.get_env(:ket, Ket.Scripts.Scratch, [])[:bundler] || Build
    t0 = System.monotonic_time(:millisecond)

    case bundler.scratch_bundle(args.source, args.lang) do
      {:error, diags} ->
        {:build_failed, diags, System.monotonic_time(:millisecond) - t0}

      {:ok, bundle} ->
        build_ms = System.monotonic_time(:millisecond) - t0

        if GenServer.call(run, :may_invoke),
          do: invoke(run, args, bundle, build_ms),
          else: :cancelled
    end
  end

  defp invoke(run, args, bundle, build_ms) do
    %{run_id: inv, target: target} = args

    sha =
      :sha256
      |> :crypto.hash(Jason.encode!(bundle))
      |> Base.encode16(case: :lower)
      |> binary_part(0, 12)

    key = Enum.join([inv, sha, target.env_id], ":")

    bridge =
      Map.merge(target, %{
        scv_id: inv,
        capabilities: args.capabilities,
        variant: :background,
        limits: @limits,
        hook: "scratch",
        script: "scratchpad",
        depth: 0,
        chain: [],
        idempotency_key: "scratch:" <> inv,
        app_user: nil,
        on_behalf_of: args.actor.on_behalf_of || args.actor.id,
        scratch: %{
          actor: args.actor,
          run_id: inv,
          read_only: args.read_only,
          mask: args[:mask],
          sink: run
        }
      })

    body = %{
      v: 1,
      env: target.env_id,
      ctx: %{
        "scratch" => %{"context" => args.context, "args" => args.args},
        "project" => %{"timezone" => args.timezone}
      }
    }

    Bridge.put_bundle(key, bundle)
    t0 = System.monotonic_time(:millisecond)

    try do
      # the sandbox pool, as scripts.test; a node without sandbox processes uses its default pool
      pool = if Router.ranked(:sandbox, key) == [], do: :default, else: :sandbox

      res =
        Runtime.invoke(key, "scratch", body,
          pool: pool,
          deadline_ms: args.timeout_ms,
          inv: inv,
          bridge_ctx: bridge,
          idempotency_key: "scratch:" <> inv
        )

      timing = %{build_ms: build_ms, invoke_ms: System.monotonic_time(:millisecond) - t0}

      # 03 §11: nothing a secret value reached leaves the run (the bridge still holds this invocation's secrets)
      case res do
        {:ok, resp} ->
          {{:ok,
            Bridge.scrub(inv, Map.take(resp, ["result", "error", "logs", "bridge", "cpu_ms"]))},
           timing}

        error ->
          {error, timing}
      end
    after
      # the bridge's tables go with a runtime restart
      if Bridge.running?(), do: Bridge.drop_bundle(key)
    end
  end
end
