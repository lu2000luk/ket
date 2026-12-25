defmodule Ket.Scripts.Replay do
  @moduledoc """
  The test harness and replay (03 §14.4), behind Op `scripts.test`. One invocation of a script version on the
  `:sandbox` pool with `ctx.invocation.dryRun = true` and a test bridge (`Ket.Scripts.Bridge.TestMode`): writes
  never happen and come back as `would_do` effects; reads answer from `mocks` (`bridge: "mock"`) or from real data
  (`"live_read"`). Nothing is recorded in `script_invocations` or the live tail, and the hook output cache (03 §6.4)
  is never read or written; a deployed handler with `deps` keeps its read-only bridge.

  Inputs (`run/3`):

    * the ctx: `fixture` (a ctx snapshot), `from: %{inv_id}` (the captured ctx of that invocation: exact, and the
      default hook and version are the captured ones) or `from: %{event_id}` (rebuilt from the stored event, the
      user's profile as of now and live KV: approximate; hook `events.trigger:<name>` by default);
    * the version: `version_key`, `version_id` (an `scv_` deployed in this env), the captured one, or the
      deployed handler of `hook` (`script` picks one by slug, `canary: true` its canary). The capabilities are the
      deployment's (or the capture's), never wider. `source` needs the build pipeline (#52): `unavailable`;
    * `bridge` (`mock` default with a fixture, `live_read` default with `from`), `mocks`, `deadline_ms` (default
      the hook's default timeout, at most 30 s), `mask_pii` (mask PII-tagged values of the ctx first: callers
      without `pii:read`).

  Output: `%{inv_id, hook, version_key, script, status, result, effects, would_do, logs, spans, error, wall_us,
  bridge, original, matches}`: `status` as `script_invocations.status` plus `invalid_result`, `original` the
  captured output of a replayed invocation (`status, result, effects, error`) and `matches` per field whether
  this run reproduced it (`reproduced` all of them).

  An external script (12 §5, `Ket.Scripts.External`) has no dry run: the test sends the hook to its integration with
  `ket-test: 1` (n8n's test webhook with `test_url: true`) and the output has the tool's answer in `response`. It
  needs `send_external: true` (the Op sets it for members and approved calls), and `version_id` may be a ready
  version that is not deployed.

  Runs on a `scripts` node: forwarded with `:erpc` from a node without the runtime. The would-do and late-log
  messages go to the process that invokes (on the scripts node) and are drained there; late logs of floating
  calls that finish after the response are dropped. `result`, `effects`, `would_do` and logs are scrubbed of the
  secret values the invocation received (03 §11).
  """

  alias Ket.Error
  alias Ket.Scripts.{Bridge, Dispatch, External, HookCatalog, Observe, Runtime}
  alias Ket.Scripts.Dispatch.{Effects, Result}
  alias Ket.Scripts.Observe.{Read, Redact, Writer}

  @max_deadline 30_000
  @capture_days 7
  @modes %{"mock" => :mock, "live_read" => :live_read}

  @doc "Runs one test invocation in the environment `target` (`env_id`, `project_id`, `org_id`). See the moduledoc."
  @spec run(map(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def run(target, input, opts \\ []) do
    with :ok <- no_source(input),
         {:ok, base} <- base(target, input, opts),
         {:ok, hook} <- hook(input, base),
         {:ok, parsed} <- HookCatalog.parse_id(hook),
         {:ok, family} <- family(parsed.family),
         {:ok, tgt} <- target_version(target, hook, input, base),
         {:ok, mode} <- mode(input, tgt),
         {:ok, ctx} <- ctx(target, input, base, opts) do
      v = HookCatalog.variant(family, parsed.variant)
      deadline = min(input[:deadline_ms] || v.default_timeout_ms, @max_deadline)
      ctx = if input[:mask_pii], do: mask(target, ctx), else: ctx

      job = %{
        target: Map.take(target, [:env_id, :project_id, :org_id]),
        hook: hook,
        background?: parsed.variant == :background,
        family: family,
        variant: v,
        tgt: tgt,
        ctx: ctx,
        mode: mode,
        mocks: stringify(input[:mocks] || %{}),
        deadline: deadline
      }

      with {:ok, out} <- execute_or_send(job, input),
           do: {:ok, compare(out, base[:original])}
    end
  end

  defp execute_or_send(%{tgt: %{runtime: :external}} = job, %{send_external: true} = input) do
    External.test(Map.put(job, :mask, input[:mask_pii] == true), test_url: input[:test_url])
  end

  defp execute_or_send(%{tgt: %{runtime: :external}}, _input),
    do:
      {:error,
       Error.new(
         :confirmation_required,
         "testing an external script calls its integration for real; a member must run or approve it"
       )}

  defp execute_or_send(job, _input), do: execute(job)

  defp no_source(%{source: s}) when is_binary(s),
    do:
      {:error,
       Error.new(
         :unavailable,
         "testing from source needs the build pipeline (#52); pass version_key or version_id"
       )}

  defp no_source(_), do: :ok

  defp family(id) do
    case HookCatalog.family(id) do
      {:ok, f} -> {:ok, f}
      :error -> {:error, Error.new(:invalid_input, "unknown hook family #{id}")}
    end
  end

  # --- the ctx ----------------------------------------------------------------------------------------------------

  defp base(target, %{from: %{} = from} = input, opts) do
    cond do
      input[:fixture] != nil ->
        {:error, Error.new(:invalid_input, "give either fixture or from, not both")}

      is_binary(from[:inv_id]) ->
        captured(target.env_id, from[:inv_id], opts)

      is_binary(from[:event_id]) ->
        with {:ok, ev} <- Read.event(target.env_id, from[:event_id], opts),
             do: {:ok, %{event: ev}}

      true ->
        {:error,
         Error.new(:invalid_input, "from needs inv_id or event_id", %{
           unsupported: Map.keys(from) -- [:inv_id, :event_id]
         })}
    end
  end

  defp base(_target, %{fixture: %{}}, _opts), do: {:ok, %{}}

  defp base(_target, _input, _opts),
    do: {:error, Error.new(:invalid_input, "give a fixture (ctx) or from: {inv_id | event_id}")}

  defp captured(env_id, inv_id, opts) do
    with {:ok, row} <- Read.invocation(env_id, inv_id, opts),
         :ok <- fresh(row),
         {:ok, %{"ctx" => ctx} = snap} <- load(row.ctx_ref) do
      {:ok,
       %{
         ctx: ctx,
         hook: snap["hook"],
         version_key: snap["version_key"],
         capabilities: snap["capabilities"] || [],
         script: snap["script"],
         script_id: snap["script_id"],
         scv_id: snap["scv_id"],
         deployment_id: snap["deployment_id"],
         original: snap["output"]
       }}
    end
  end

  defp fresh(%{ctx_ref: nil}),
    do:
      {:error,
       Error.new(
         :not_found,
         "this invocation has no captured ctx (failures and a sample of ok invocations are captured)"
       )}

  defp fresh(%{ts: ts}) do
    if DateTime.diff(DateTime.utc_now(), ts, :day) < @capture_days,
      do: :ok,
      else: {:error, Error.new(:not_found, "the captured ctx has expired (7 days)")}
  end

  defp load(ref) do
    case Observe.load_capture(ref) do
      {:ok, snap} -> {:ok, snap}
      {:error, :not_found} -> {:error, Error.new(:not_found, "the captured ctx is gone")}
      {:error, :invalid} -> {:error, Error.new(:internal, "the captured ctx is unreadable")}
    end
  end

  defp hook(%{hook: h}, _base) when is_binary(h), do: {:ok, h}
  defp hook(_input, %{hook: h}) when is_binary(h), do: {:ok, h}
  defp hook(_input, %{event: ev}), do: {:ok, "events.trigger:" <> ev.name}
  defp hook(_input, _base), do: {:error, Error.new(:invalid_input, "hook is required")}

  defp ctx(_target, %{fixture: %{} = f}, _base, _opts), do: {:ok, stringify(f)}
  defp ctx(_target, _input, %{ctx: ctx}, _opts), do: {:ok, ctx}

  defp ctx(target, _input, %{event: ev}, _opts) do
    {:ok,
     %{
       "event" => %{
         "id" => ev.uuid,
         "name" => ev.name,
         "ts" => ev.ts,
         "receivedAt" => ev.received_at,
         "props" => ev.props,
         "sessionId" => ev.session_id,
         "deviceId" => ev.device_id,
         "source" => "sdk",
         "context" => stringify(ev.context)
       },
       "user" => user(target.env_id, ev),
       "client" => nil,
       "userTriggerCount" => 0
     }}
  end

  # the profile as of now (03 §14.4: approximate); no profile within 200 ms leaves props empty
  defp user(_env_id, %{user_id: nil}), do: nil

  defp user(env_id, ev) do
    base = %{
      "id" => ev.user_id,
      "appId" => ev.app_user_id,
      "anonymousId" => ev.anonymous_id,
      "verified" => false,
      "props" => %{},
      "propsLoaded" => false,
      "counts" => %{}
    }

    case Ket.Shard.user_profile(env_id, ev.user_id, timeout: 200) do
      {:ok, p} ->
        Map.merge(base, %{
          "props" => stringify(Map.get(p, :props) || %{}),
          "propsLoaded" => true,
          "counts" => stringify(Map.get(p, :event_counts) || %{})
        })

      _ ->
        base
    end
  catch
    _, _ -> base_user(ev)
  end

  defp base_user(ev), do: %{"id" => ev.user_id, "props" => %{}, "propsLoaded" => false}

  defp mask(target, ctx), do: Redact.mask_pii(ctx, Writer.pii_keys(target.project_id))

  defp mode(_input, %{runtime: :external}), do: {:ok, :mock}

  defp mode(input, tgt) do
    # a version not deployed here runs its manifest's declared capabilities, which nobody granted (scripts:grant):
    # it reads mocks only, unless the caller may grant them (`live_read_undeployed`)
    locked =
      tgt[:capabilities] not in [nil, []] and tgt[:undeployed] == true and
        input[:live_read_undeployed] != true

    default = if input[:from] && not locked, do: "live_read", else: "mock"

    case Map.fetch(@modes, input[:bridge] || default) do
      {:ok, :live_read} when locked ->
        {:error,
         Error.new(
           :forbidden,
           "this version is not deployed here and declares capabilities nobody granted: test it with bridge mock, or deploy it first"
         )}

      {:ok, m} ->
        {:ok, m}

      :error ->
        {:error, Error.new(:invalid_input, "bridge must be mock or live_read")}
    end
  end

  # --- the version ------------------------------------------------------------------------------------------------

  # an external version (12 §5) is tested deployed or not; its key is its `scv_` id
  defp target_version(target, hook, input, base) do
    scv = external_scv(input, base)

    case scv && find(target.env_id, hook, &(&1.scv_id == scv)) do
      {h, %{runtime: :external} = t} ->
        {:ok, target(h, t)}

      _ ->
        case scv && External.undeployed(target.project_id, scv) do
          %{} = tgt -> {:ok, tgt}
          _ -> version(target.env_id, hook, input, base)
        end
    end
  end

  defp external_scv(%{version_key: k}, _base) when is_binary(k), do: bare(k)
  defp external_scv(%{version_id: id}, _base) when is_binary(id), do: id
  defp external_scv(_input, %{version_key: k}) when is_binary(k), do: bare(k)
  defp external_scv(_input, _base), do: nil

  defp bare(key), do: unless(String.contains?(key, ":"), do: key)

  defp version(env_id, hook, %{version_key: key} = input, _base) when is_binary(key) do
    if key =~ ~r/\Ascv_\w+(:\w+){1,2}\z/ do
      case find(env_id, hook, &(&1.version_key == key)) do
        {h, t} ->
          {:ok, target(h, t)}

        # `capabilities`: set only by `run_cases/3`, the manifest grants of a version not deployed here
        nil ->
          {:ok,
           %{
             version_key: key,
             scv_id: scv(key),
             capabilities: input[:capabilities] || [],
             script: input[:script],
             undeployed: true
           }}
      end
    else
      {:error, Error.new(:invalid_input, "version_key must be scv_<id>:<sha12>:<env8>")}
    end
  end

  defp version(env_id, hook, %{version_id: id}, _base) when is_binary(id) do
    case find(env_id, hook, &(&1.scv_id == id)) do
      {h, t} ->
        {:ok, target(h, t)}

      nil ->
        {:error,
         Error.new(
           :not_found,
           "version #{id} is not deployed in this environment; pass version_key"
         )}
    end
  end

  defp version(_env_id, _hook, _input, %{version_key: key} = base) when is_binary(key) do
    {:ok,
     %{
       version_key: key,
       scv_id: base.scv_id || scv(key),
       capabilities: base.capabilities,
       script: base.script,
       script_id: base.script_id,
       deployment_id: base.deployment_id
     }}
  end

  defp version(env_id, hook, input, _base) do
    hs =
      env_id
      |> Dispatch.handlers(hook)
      |> Enum.filter(&(input[:script] in [nil, &1.script]))

    case hs do
      [h | _] ->
        t = if input[:canary] == true and h[:canary], do: h.canary, else: h.stable
        {:ok, target(h, t)}

      [] ->
        {:error,
         Error.new(
           :not_found,
           "no deployed handler of #{hook} in this environment; pass version_key"
         )}
    end
  end

  # a deployed target matching `pred`, preferring the hook's own handlers
  defp find(env_id, hook, pred) do
    entries =
      case Dispatch.Registry.entry(env_id) do
        {_, %{hooks: hooks}} ->
          own = for {^hook, {_, _, hs}} <- hooks, h <- hs, do: h
          # another hook's `deps` (03 §6.4) say nothing about this one
          own ++ for {id, {_, _, hs}} <- hooks, id != hook, h <- hs, do: Map.delete(h, :deps)

        _ ->
          []
      end

    Enum.find_value(entries, fn h ->
      t = Enum.find([h.stable, h[:canary]], &(&1 != nil and pred.(&1)))
      t && {h, t}
    end)
  end

  defp target(h, t) do
    %{
      version_key: t.version_key,
      scv_id: t.scv_id,
      capabilities: t[:capabilities] || [],
      script: h.script,
      script_id: h[:script_id],
      deployment_id: t.deployment_id,
      grants: t[:grants],
      on_behalf_of: t[:on_behalf_of],
      # 03 §6.4: a hook with deps keeps its read-only bridge in a test (the cache itself is bypassed)
      cached: is_list(Map.merge(h, t[:cache] || %{})[:deps])
    }
    |> Map.merge(Map.take(t, [:runtime, :external, :number]))
  end

  defp scv(key), do: key |> String.split(":") |> hd()

  # --- the invocation ---------------------------------------------------------------------------------------------

  @doc false
  # runs on a scripts node; the invoking process receives the would-do and late messages
  def execute(job) do
    if :ets.whereis(:ket_wd_procs) != :undefined do
      invoke(job)
    else
      case Ket.Cluster.members(:scripts) do
        [] ->
          {:error, Error.new(:unavailable, "no node runs scripts")}

        nodes ->
          node = Enum.random(nodes)

          try do
            :erpc.call(node, __MODULE__, :execute, [job], job.deadline + 10_000)
          catch
            _, _ -> {:error, Error.new(:unavailable, "the scripts node did not answer")}
          end
      end
    end
  end

  defp invoke(job) do
    inv = Ket.ID.generate("inv")
    t = job.tgt
    idem = "test:" <> inv

    bridge =
      Map.merge(job.target, %{
        scv_id: t.scv_id,
        capabilities: t.capabilities,
        grants: t[:grants],
        on_behalf_of: t[:on_behalf_of],
        variant: if(job.background?, do: :background, else: :sync),
        request_path: job.family.request_path? and not job.background?,
        hook: job.hook,
        family: job.family.id,
        ops_allowed: job.variant.ops_allowed,
        limits: job.variant.limits,
        depth: 0,
        chain: [],
        script: t[:script],
        script_id: t[:script_id],
        deployment_id: t[:deployment_id],
        idempotency_key: idem,
        app_user: nil,
        cached: t[:cached] == true,
        test: %{mode: job.mode, mocks: job.mocks, sink: self()}
      })

    ctx =
      Map.update(job.ctx, "invocation", %{"dryRun" => true}, fn
        %{} = i -> Map.put(i, "dryRun", true)
        _ -> %{"dryRun" => true}
      end)

    t0 = System.monotonic_time(:microsecond)

    resp =
      Runtime.invoke(t.version_key, job.hook, %{v: 1, env: job.target.env_id, ctx: ctx},
        pool: :sandbox,
        deadline_ms: job.deadline,
        inv: inv,
        bridge_ctx: bridge,
        idempotency_key: idem
      )

    wall = System.monotonic_time(:microsecond) - t0
    {status, result, effects, error} = classify(resp, job.variant)

    body =
      case resp do
        {:ok, %{} = m} -> m
        _ -> %{}
      end

    {would_do, late} = drain(inv, [], [])

    # 03 §11: nothing a secret value reached leaves the test (the bridge still holds this invocation's secrets)
    %{"result" => result, "effects" => effects, "would_do" => would_do, "late" => late} =
      Bridge.scrub(inv, %{
        "result" => result,
        "effects" => effects,
        "would_do" => would_do,
        "late" => late
      })

    {:ok,
     %{
       inv_id: inv,
       hook: job.hook,
       version_key: t.version_key,
       script: t[:script],
       mode: Atom.to_string(job.mode),
       status: status,
       result: result,
       effects: effects,
       would_do: would_do,
       logs: List.wrap(body["logs"]) ++ late,
       spans: List.wrap(body["spans"]),
       error: error,
       wall_us: wall,
       bridge: %{
         calls: get_in(body, ["bridge", "calls"]) || 0,
         us: get_in(body, ["bridge", "us"]) || 0
       }
     }}
  end

  # what the bridge reported for `inv` (its calls finished before the response came back): would-do entries and
  # late log lines (late errors as `error` lines) already here
  defp drain(inv, wd, late) do
    receive do
      {:ket_would_do, ^inv, entry} ->
        drain(inv, [entry | wd], late)

      {:ket_late, ^inv, %{logs: logs, errors: errors}} ->
        errs =
          for e <- List.wrap(errors),
              is_map(e),
              do: %{"lvl" => "error", "msg" => "late error #{e["name"]}: #{e["message"]}"}

        drain(inv, wd, Enum.reverse(List.wrap(logs) ++ errs, late))
    after
      0 -> {Enum.reverse(wd), Enum.reverse(late)}
    end
  end

  defp classify({:error, %Error{code: :script_timeout, message: m}}, _v),
    do: {"timeout", nil, [], %{name: "script_timeout", message: m}}

  defp classify({:error, %Error{code: :script_killed, message: m}}, _v),
    do: {"killed", nil, [], %{name: "script_killed", message: m}}

  defp classify({:error, %Error{code: code, message: m}}, _v),
    do: {"error", nil, [], %{name: Atom.to_string(code), message: m}}

  defp classify({:ok, %{"error" => %{} = e}}, _v),
    do:
      {"error", nil, [],
       %{
         name: to_string(e["name"]),
         message: e["message"] |> to_string() |> Redact.scrub(),
         stack: e["stack"]
       }}

  defp classify({:ok, resp}, v) do
    result = resp["result"]
    effects = List.wrap(resp["effects"])

    cond do
      not Result.valid?(v.result_schema, result) ->
        {"invalid_result", result, effects,
         %{name: "InvalidResult", message: "the result does not match the hook"}}

      match?({:error, _}, Effects.apply(v.effects_allowed, effects, :return)) ->
        {"effect_rejected", result, effects,
         %{name: "EffectRejected", message: "an effect is unknown or not allowed in this hook"}}

      true ->
        {"ok", result, effects, nil}
    end
  end

  defp compare(out, nil), do: Map.merge(out, %{original: nil, matches: nil})

  defp compare(out, original) do
    status = original["status"] == out.status
    result = original["result"] == out.result
    effects = (original["effects"] || []) == out.effects

    Map.merge(out, %{
      original: original,
      matches: %{
        status: status,
        result: result,
        effects: effects,
        reproduced: status and result and effects
      }
    })
  end

  defp stringify(m), do: m |> Jason.encode!() |> Jason.decode!()
end
