defmodule Ket.Scripts.ElixirHooks.Runner do
  @moduledoc false
  # 03 §13 Execution: one invocation of an Elixir hook in `Task.Supervisor.async_nolink` under
  # `Ket.Scripts.ElixirHooks.TaskSup`, with a ~64 MB heap limit (kill) and the hook deadline (`Task.yield/2`, then
  # `Task.shutdown(:brutal_kill)`). The answer has the shape of a workerd `/invoke` response (03 §4.1), so the
  # dispatcher treats both runtimes alike: `{:ok, %{"result", "effects", "logs"}}`, `{:ok, %{"error" => …}}` when
  # the handler failed, or `{:error, %Ket.Error{code: :script_timeout | :script_killed | :script_unavailable}}`.
  alias Ket.Error
  alias Ket.Hooks.API
  alias Ket.Scripts.Bridge
  alias Ket.Scripts.ElixirHooks
  alias Ket.Scripts.ElixirHooks.Loader

  @sup Ket.Scripts.ElixirHooks.TaskSup
  # ≈ 64 MB: limits for bugs (an accidental infinite list), not containment
  @max_heap_words 8_000_000
  @max_logs 500
  @max_line 4_096

  @doc """
  Invokes `hook` of the loaded `key` with `ctx`. Opts: `:deadline_ms` (required), `:bridge_ctx` (the invocation's
  bridge context, see `Ket.Scripts.Bridge`; without it every API call is `unavailable`), `:request_id`,
  `:idempotency_key`, `:dry_run` (writes captured as `would_do`, returned in the answer), `:inv` (the invocation
  id, default a new one), `:load` (`%{sha256}`: load the stored archive when this node does not have `key`).
  """
  def invoke(key, hook, ctx, opts) do
    meta = %{pool: :elixir, version_key: key, hook: hook}

    :telemetry.span([:ket, :scripts, :invoke], meta, fn ->
      res = run(key, hook, ctx, opts)
      {res, Map.put(meta, :status, status(res))}
    end)
  end

  defp status({:ok, %{"error" => _}}), do: :script_error
  defp status({:ok, _}), do: :ok
  defp status({:error, %Error{code: c}}), do: c

  defp run(key, hook, ctx, opts) do
    case entry(key, opts[:load]) do
      {:error, _} = e ->
        e

      %{module: mod} ->
        deadline_ms = Keyword.fetch!(opts, :deadline_ms)

        # the dispatcher's id: one id for the observe record, the bridge counters and API.invocation_id
        inv = opts[:inv] || Ket.ID.generate("inv")
        deadline = now_ms() + deadline_ms
        ref = make_ref()
        api = api(inv, hook, deadline, ref, opts)

        out = limited(fn -> mod.handle(hook, ctx, api) end, deadline_ms)
        {logs, would_do} = drain(ref)
        out |> answer(logs, would_do, opts) |> scrub(inv)
    end
  end

  # a deployed version (`load: %{sha256}`) loads on its first dispatch on this node
  # shortcut: it then stays loaded until the node restarts; unload it after its last deployment ends (03 §13) if
  # code memory of retired versions ever matters
  defp entry(key, load) do
    case Loader.fetch(key) do
      nil when is_map(load) ->
        lazy_load(key, load)

      nil ->
        {:error, Error.new(:script_unavailable, "Elixir hook #{key} is not loaded on this node")}

      entry ->
        entry
    end
  end

  defp lazy_load(key, load) do
    case Loader.ensure(key, fn -> ElixirHooks.fetch_archive(load) end, load) do
      {:ok, entry} ->
        entry

      {:error, e} ->
        {:error, Error.new(:script_unavailable, "Elixir hook #{key} did not load: #{e.message}")}
    end
  end

  # 03 §11: logs, error and would_do never carry a secret value the bridge gave this invocation
  defp scrub({:ok, resp}, inv) do
    case Map.take(resp, ["logs", "error", "would_do"]) do
      parts when map_size(parts) == 0 -> {:ok, resp}
      parts -> {:ok, Map.merge(resp, Bridge.scrub(inv, parts))}
    end
  end

  defp scrub(other, _inv), do: other

  # runs `fun` in its own process under the heap limit and `timeout_ms`: `{:ok, value}`, `{:exit, reason}` or nil
  defp limited(fun, timeout_ms) do
    task =
      Task.Supervisor.async_nolink(@sup, fn ->
        Process.flag(:max_heap_size, %{size: @max_heap_words, kill: true, error_logger: false})
        guarded(fun)
      end)

    Task.yield(task, max(timeout_ms, 0)) || Task.shutdown(task, :brutal_kill)
  end

  defp guarded(fun) do
    fun.()
  rescue
    e -> {:raised, Exception.format(:error, e, __STACKTRACE__)}
  catch
    kind, reason -> {:raised, Exception.format(kind, reason, __STACKTRACE__)}
  end

  defp answer({:ok, {:ok, result, effects}}, logs, would_do, opts) when is_list(effects) do
    case Jason.encode(%{"result" => result, "effects" => effects}) do
      {:ok, json} ->
        {:ok, json |> Jason.decode!() |> Map.put("logs", logs) |> dry(would_do, opts)}

      {:error, _} ->
        failed("Error", "the result or effects are not JSON values", logs, would_do, opts)
    end
  end

  defp answer({:ok, {:error, reason}}, logs, would_do, opts),
    do: failed("Error", brief(reason), logs, would_do, opts)

  defp answer({:ok, {:raised, text}}, logs, would_do, opts),
    do: failed("Exception", String.slice(text, 0, @max_line), logs, would_do, opts)

  defp answer({:ok, other}, logs, would_do, opts),
    do:
      failed(
        "Error",
        "handle/3 must return {:ok, result, effects} or {:error, reason}, got #{brief(other)}",
        logs,
        would_do,
        opts
      )

  defp answer({:exit, :killed}, _logs, _would_do, _opts),
    do: {:error, Error.new(:script_killed, "the handler went over its heap limit")}

  defp answer({:exit, reason}, logs, would_do, opts),
    do: failed("Exit", brief(reason), logs, would_do, opts)

  defp answer(nil, _logs, _would_do, _opts),
    do: {:error, Error.new(:script_timeout, "deadline exceeded")}

  defp failed(name, message, logs, would_do, opts),
    do:
      {:ok,
       dry(
         %{"error" => %{"name" => name, "message" => message}, "effects" => [], "logs" => logs},
         would_do,
         opts
       )}

  defp dry(map, would_do, opts),
    do: if(opts[:dry_run], do: Map.put(map, "would_do", would_do), else: map)

  # --- the API handed to the handler ------------------------------------------------------------------------

  defp api(inv, hook, deadline, ref, opts) do
    bridge = opts[:bridge_ctx]
    owner = self()
    dry? = opts[:dry_run] == true

    call =
      bridge &&
        Map.merge(bridge, %{
          inv: inv,
          version_key: bridge[:version_key],
          deadline_mono_ms: deadline,
          request_id: opts[:request_id]
        })

    %API{
      env_id: bridge[:env_id],
      project_id: bridge[:project_id],
      org_id: bridge[:org_id],
      hook: hook,
      script: bridge[:script],
      invocation_id: inv,
      idempotency_key: opts[:idempotency_key],
      deadline_mono_ms: deadline,
      dry_run: dry?,
      call: fn op, args -> bridge_call(call, op, args, dry?, owner, ref) end,
      log: fn level, msg -> send(owner, {ref, :log, level, msg}) end
    }
  end

  defp bridge_call(call, op, args, dry?, owner, ref) do
    cond do
      dry? and write?(op) ->
        send(owner, {ref, :would_do, %{"op" => op, "args" => args}})
        {:ok, nil}

      call == nil ->
        {:error, Error.new(:unavailable, "this invocation has no bridge context")}

      not Bridge.running?() ->
        {:error, Error.new(:unavailable, "the bridge does not run on this node")}

      true ->
        case Bridge.Dispatch.run(call, op, stringify(args)) do
          {:ok, data} -> {:ok, data}
          {:error, code, msg, details} -> {:error, Error.new(code, msg, details || %{})}
        end
    end
  end

  # the bridge's handlers read string keys, as they arrive from JSON
  defp stringify(args), do: args |> Jason.encode!() |> Jason.decode!()

  @doc false
  # ops that change state: captured instead of run by a dry run
  def write?(op) do
    case Bridge.Catalog.fetch(op) do
      # `messaging:send` writes too (R-28)
      {:ok, {cap, _}} when is_binary(cap) -> not String.ends_with?(cap, ":read")
      _ -> op == "net.fetch"
    end
  end

  defp drain(ref), do: drain(ref, [], [])

  defp drain(ref, logs, would_do) do
    receive do
      {^ref, :log, level, msg} ->
        logs =
          if length(logs) < @max_logs,
            do: [%{"lvl" => to_string(level), "msg" => String.slice(msg, 0, @max_line)} | logs],
            else: logs

        drain(ref, logs, would_do)

      {^ref, :would_do, w} ->
        drain(ref, logs, [w | would_do])
    after
      0 -> {Enum.reverse(logs), Enum.reverse(would_do)}
    end
  end

  # --- utils.ext.<name> (bridge op ext.call) -----------------------------------------------------------------

  @doc """
  Bridge op `ext.call` (`utils.ext.<name>(args)` in a JS script): runs ext function `name` of an Elixir hook
  version deployed in the invocation's environment, else of a loaded plugin, in a task under the remaining deadline.
  """
  def ext_call(call, %{"name" => name} = args) when is_binary(name) do
    case find_ext(call, name) do
      nil ->
        {:error, Error.new(:not_found, "no ext function #{name} is loaded")}

      fun ->
        remaining = (call[:deadline_mono_ms] || now_ms() + 1_000) - now_ms()

        fn -> fun.(Map.get(args, "args", %{})) end
        |> limited(remaining)
        |> ext_answer(name)
    end
  end

  def ext_call(_call, _args), do: {:error, Error.new(:invalid_input, "ext.call needs name")}

  defp ext_answer({:ok, {:ok, value}}, _name), do: json_value(value)

  defp ext_answer({:ok, {:error, reason}}, _name),
    do: {:error, Error.new(:invalid_input, brief(reason))}

  defp ext_answer({:ok, {:raised, _}}, name),
    do: {:error, Error.new(:script_error, "ext function #{name} raised")}

  defp ext_answer({:ok, other}, _name),
    do: {:error, Error.new(:script_error, "ext function returned #{brief(other)}")}

  defp ext_answer(nil, name),
    do: {:error, Error.new(:deadline_exceeded, "ext function #{name} timed out")}

  defp ext_answer({:exit, _}, name),
    do: {:error, Error.new(:script_error, "ext function #{name} was killed")}

  defp json_value(value) do
    case Jason.encode(value) do
      {:ok, json} -> {:ok, Jason.decode!(json)}
      {:error, _} -> {:error, Error.new(:script_error, "ext function returned a non-JSON value")}
    end
  end

  # the environment's deployed Elixir versions first (priority order of their handlers), then plugins by name
  defp find_ext(call, name) do
    keys = env_keys(call[:env_id])

    Enum.find_value(keys, fn k -> get_in(Loader.fetch(k) || %{}, [:ext, name]) end) ||
      Loader.entries()
      |> Enum.filter(&(&1.kind == :plugin))
      |> Enum.sort_by(& &1.key)
      |> Enum.find_value(&Map.get(&1.ext, name))
  end

  defp env_keys(nil), do: []

  defp env_keys(env_id) do
    case Ket.Scripts.Dispatch.Registry.entry(env_id) do
      {_, %{hooks: hooks}} ->
        for {_, {_, _, hs}} <- hooks,
            h <- hs,
            t <- [h[:stable], h[:canary]],
            is_map(t) and t[:runtime] == :elixir,
            uniq: true,
            do: t.version_key

      nil ->
        []
    end
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  defp brief(term),
    do: if(is_binary(term), do: term, else: inspect(term, limit: 5, printable_limit: 200))
end
