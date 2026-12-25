defmodule Ket.Scripts.Bridge.Dispatch do
  @moduledoc false
  # Authority checks and op execution, transport-free. Errors are `{:error, code, message, details | nil}` with
  # `code` one of the bridge codes of 03 §5.2.
  alias Ket.{Actor, Error}
  alias Ket.Scripts.Bridge.{Catalog, Grants, Handlers, Registry, Secrets, TestMode}
  alias Ket.Scripts.{HookCatalog, Runtime}
  alias Ket.Scripts.Observe.Redact

  require Logger

  @inflight :ket_inflight
  @op ~r/\A[a-z][a-z0-9_]*(\.[a-z0-9_]+)*\z/
  # ops with their own per-invocation counter (03 §5.4 limits table)
  @metered %{
    "net.fetch" => :net_fetch,
    "appdb.query" => :appdb_query,
    # a call to another instance counts as a connector query (21 §10)
    "ket_peers.op" => :appdb_query,
    "ket_peers.sql" => :appdb_query
  }

  @doc "The live call context of invocation `inv`, or the error that rejects every call of it."
  def authorize(inv, opts \\ [])

  def authorize(inv, opts) when is_binary(inv) do
    now = System.monotonic_time(:millisecond)

    with [{_, _, _, deadline, key, status}] <- :ets.lookup(@inflight, inv),
         {:ok, ctx} <- Registry.context(inv) do
      tail = Runtime.tail_ms()

      # a returned (`:finished`) invocation takes every op until deadline + tail: a sync hook's floating calls and
      # `invocation.complete` (03 §5.3); a running one past its deadline may only report
      cond do
        status == :finished and now <= deadline + tail -> ok(ctx, inv, key, deadline + tail)
        status != :running -> ended()
        now > deadline + if(opts[:tail], do: tail, else: 0) -> deadline_passed()
        true -> ok(ctx, inv, key, deadline)
      end
    else
      _ -> ended()
    end
  end

  def authorize(_inv, _opts),
    do: {:error, :forbidden_capability, "missing ket-invocation", nil}

  defp ok(ctx, inv, key, deadline),
    do: {:ok, Map.merge(ctx, %{inv: inv, version_key: key, deadline_mono_ms: deadline})}

  defp ended,
    do: {:error, :forbidden_capability, "invocation_ended: unknown or finished invocation", nil}

  defp deadline_passed, do: {:error, :deadline_exceeded, "invocation deadline passed", nil}

  @doc "Runs `op` with `args` (a decoded JSON object) for `call`."
  def run(call, op, args) do
    # metric label: only known op names, so a script cannot grow the series without bound
    label = if valid_op(op) == :ok and match?({:ok, _}, lookup(op)), do: op, else: "invalid"

    :telemetry.span([:ket, :scripts, :bridge, :call], %{op: label}, fn ->
      t0 = System.monotonic_time(:microsecond)
      result = Ket.Trace.child(call[:trace], fn -> execute(call, op, args) end)
      # 03 §6.4: a hook with deps whose call failed (even if the script caught it) is not cached
      if call[:cached] == true and match?({:error, _, _, _}, result),
        do: Registry.count(call.inv, :failed, 1)

      scratch_call(call, label, args, result, System.monotonic_time(:microsecond) - t0)
      {result, %{op: label, status: status(result)}}
    end)
  end

  # 03 §22: a scratch run streams each bridge call (its log flushes are the `log` events themselves)
  defp scratch_call(%{scratch: %{sink: sink}} = call, op, args, result, us)
       when op != "log.flush" do
    text =
      case Jason.encode(Secrets.scrub(call.inv, args)) do
        {:ok, json} -> json |> Redact.scrub() |> String.slice(0, 1_024)
        _ -> nil
      end

    send(
      sink,
      {:ket_scratch, call.inv,
       {:call, %{op: op, args: text, status: to_string(status(result)), us: us}}}
    )
  end

  defp scratch_call(_call, _op, _args, _result, _us), do: :ok

  defp status({:ok, _}), do: :ok
  defp status({:error, code, _, _}), do: code

  defp execute(call, op, args) do
    # rejected calls count too, so a loop of bad calls hits the cap
    with :ok <- within_cap(call),
         :ok <- valid_op(op),
         {:ok, {cap, handler}} <- lookup(op),
         :ok <- hook_allows(call, op),
         :ok <- scratch_allows(call, op, cap, handler),
         :ok <- allowed(call, cap),
         {:ok, args} <- object(args),
         :ok <- cached_allows(call, op, cap, handler, args),
         :ok <- Grants.check(call, op, args),
         :ok <- metered(call, op) do
      call[:test]
      |> run_handler(handler, call, op, args)
      |> scratch_audit(call, op, cap, handler)
      |> scratch_mask(call, handler)
    end
  end

  # OD-26 for a scratch caller without pii:read: what non-Op handlers answer has PII-tagged values masked (an Op
  # masks its own output for that caller)
  defp scratch_mask({:ok, data}, %{scratch: %{mask: %MapSet{} = keys}}, handler)
       when elem(handler, 0) != :op,
       do: {:ok, Redact.mask_pii(data, keys)}

  defp scratch_mask(result, _call, _handler), do: result

  # 03 §22: a scratch run is read-only unless started with allow_writes (ext.call counts as a write: its effects are
  # unknown); utils.scratchpad is its alone, and
  # secrets.get (no catalog capability) needs the caller's secrets:read
  defp scratch_allows(%{scratch: %{} = s} = call, op, cap, handler) do
    cond do
      s.read_only and (writes?(cap, handler) or op == "ext.call") ->
        {:error, :forbidden_capability,
         "#{op} writes: this scratch run is read-only (start it with allow_writes)",
         %{reason: "scratch_read_only"}}

      op == "secrets.get" and "secrets:read" not in call.capabilities ->
        {:error, :forbidden_capability, "reading secrets needs secrets:read", nil}

      true ->
        :ok
    end
  end

  defp scratch_allows(_call, "scratchpad." <> _, _cap, _handler),
    do:
      {:error, :forbidden_capability, "utils.scratchpad is only available in a scratch run",
       %{reason: "not_scratch"}}

  defp scratch_allows(_call, _op, _cap, _handler), do: :ok

  # 03 §6.4 (R-27): a hook with `deps` may be answered from the cache instead of running, so it gets read ops only:
  # no writes, events.trigger, jobs, offers, journeys or ext.call; net.fetch GET/HEAD; ai.complete and ai.inference
  # are reads here (the call itself is never cached, R-29) and
  # appdb.query runs with read access (Grants.connector/2)
  defp cached_allows(%{cached: true}, op, cap, handler, args) do
    read? =
      case op do
        "net.fetch" -> String.upcase(to_string(args["method"] || "GET")) in ["GET", "HEAD"]
        op when op in ["ai.complete", "ai.inference", "appdb.query", "log.flush"] -> true
        "ext.call" -> false
        _ -> not writes?(cap, handler)
      end

    if read?,
      do: :ok,
      else:
        {:error, :read_only_cached_hook,
         "#{op} is not available in a hook with deps: its result is cached, so it may only read",
         %{reason: "read_only_cached_hook"}}
  end

  defp cached_allows(_call, _op, _cap, _handler, _args), do: :ok

  @doc false
  # whether an op writes: a capability other than `<resource>:read`, or an Op that is not `risk: :read`
  def writes?(cap, handler) do
    (is_binary(cap) and not String.ends_with?(cap, ":read")) or
      case handler do
        {:op, name} -> op_writes?(name)
        {:op, name, _} -> op_writes?(name)
        _ -> false
      end
  end

  defp op_writes?(name) do
    case ops().fetch(name) do
      {:ok, op} -> op.risk != :read
      :error -> false
    end
  end

  # a scratch write through a non-Op handler gets its audit row here (Ops audit themselves, as the member)
  defp scratch_audit({:ok, _} = ok, %{scratch: %{actor: a, run_id: run}} = call, op, cap, handler)
       when elem(handler, 0) != :op do
    with true <- writes?(cap, handler),
         {:error, _} <-
           Ket.Audit.record(%{
             org_id: call.org_id,
             project_id: call.project_id,
             env_id: call.env_id,
             actor_kind: Atom.to_string(a.kind),
             actor_id: a.id,
             on_behalf_of: a.on_behalf_of,
             key_id: a.key_id,
             via: "scratchpad",
             op: "bridge:" <> op,
             resource_type: "scripts",
             resource_id: run,
             changes: %{"run_id" => [nil, run]},
             request_id: run
           }) do
      Logger.error("scratch run #{run}: the audit row of #{op} failed")
    end

    ok
  end

  defp scratch_audit(result, _call, _op, _cap, _handler), do: result

  defp run_handler(nil, handler, call, _op, args), do: invoke(handler, call, args)

  # scripts.test (03 §14.4): writes become would-do effects, mock reads answer from fixtures
  defp run_handler(test, handler, call, op, args),
    do: TestMode.run(test, call, op, args, fn -> invoke(handler, call, args) end)

  @doc """
  The per-invocation limits of `call` (03 §5.4): its context's `limits`, else those of its variant (request-path
  sync, other sync, `.background`, durable) from `Ket.Scripts.HookCatalog.limits/1`; `max_calls` overrides
  `bridge_calls`.
  """
  def limits(call) do
    base =
      call[:limits] ||
        HookCatalog.limits(if(call[:request_path], do: :request_path, else: call.variant))

    if call[:max_calls], do: Map.put(base, :bridge_calls, call.max_calls), else: base
  end

  @doc "Counts `bytes` of response data sent back into the invocation; `quota_exceeded` past its limit."
  def account_bytes(call, bytes) do
    limit = limits(call).response_bytes

    if Registry.count(call.inv, :response_bytes, bytes) > limit,
      do: {:error, :quota_exceeded, "more than #{limit} response bytes in this invocation", nil},
      else: :ok
  end

  # 03 §5.3 step 2: the hook variant's op allowlist (`insights.transform` has none; request-path sync hooks may not
  # call flags.set_state). Contexts without `ops_allowed` (tests, replay) skip it.
  defp hook_allows(call, op) do
    case call[:ops_allowed] do
      nil ->
        :ok

      ops ->
        if op in ops,
          do: :ok,
          else:
            {:error, :forbidden_capability,
             "#{op} is not available in #{call[:hook] || "this hook"}", refused(call, op)}
    end
  end

  # R-29: model inference inside a provider's conversion hook would recurse into the proxy
  defp refused(call, op) when op in ["ai.inference", "ai.complete"] do
    if String.starts_with?(to_string(call[:family] || call[:hook]), "ai.provider."),
      do: %{reason: "recursion"}
  end

  defp refused(_call, _op), do: nil

  defp metered(call, op) do
    case @metered do
      %{^op => counter} ->
        limit = Map.fetch!(limits(call), counter)

        if Registry.count(call.inv, counter, 1) > limit,
          do: {:error, :quota_exceeded, "more than #{limit} #{op} calls in this invocation", nil},
          else: :ok

      _ ->
        :ok
    end
  end

  @doc "Runs host-only `invocation.complete`."
  def complete(call, args) do
    with {:ok, args} <- object(args),
         do: guard(call, fn -> Handlers.invocation_complete(call, args) end)
  end

  defp valid_op(op) do
    if is_binary(op) and byte_size(op) <= 64 and Regex.match?(@op, op),
      do: :ok,
      else: {:error, :invalid_input, "invalid op name", nil}
  end

  defp lookup(op) do
    case Catalog.fetch(op) do
      {:ok, entry} -> {:ok, entry}
      :error -> {:error, :not_found, "unknown op #{op}", nil}
    end
  end

  defp allowed(_call, nil), do: :ok

  defp allowed(call, cap) do
    if Enum.any?(call.capabilities, &Ket.Authz.covers?(&1, cap)),
      do: :ok,
      else: {:error, :forbidden_capability, "this invocation lacks the #{cap} capability", nil}
  end

  defp within_cap(call) do
    limit = limits(call).bridge_calls

    if Registry.count_call(call.inv) > limit,
      do: {:error, :quota_exceeded, "more than #{limit} bridge calls in this invocation", nil},
      else: :ok
  end

  defp object(args) when is_map(args), do: {:ok, args}
  defp object(_), do: {:error, :invalid_input, "args must be an object", nil}

  defp invoke({:unavailable, what}, _call, _args),
    do: {:error, :unavailable, "not available yet: " <> what, nil}

  defp invoke({:op, name}, call, args), do: guard(call, fn -> run_op(name, call, args) end)

  # a script capability that stands for an Op permission (`policies` runs the experiments:* policies Ops)
  defp invoke({:op, name, also}, call, args) do
    call = Map.update!(call, :capabilities, &Enum.uniq((&1 || []) ++ [also]))
    guard(call, fn -> run_op(name, call, args) end)
  end

  defp invoke({mod, fun}, call, args), do: guard(call, fn -> apply(mod, fun, [call, args]) end)

  # The Op registry depends on this boundary (the script_* Ops), so it is resolved at run time here instead of
  # being a compile-time dependency (Boundary forbids the cycle).
  defp ops, do: Application.get_env(:ket, :op_registry, Module.concat(["Ket", "Ops"]))

  @doc false
  # the Op's scope id is the invocation's, whatever the script sent (staging must never reach production)
  def run_op(name, call, args, opts \\ []) do
    case ops().fetch(name) do
      # the peering endpoints (21 §8) have no scope and take another credential
      {:ok, %{scope: :instance}} ->
        {:error, Error.new(:not_found, "unknown op #{name}")}

      {:ok, op} ->
        field = Map.fetch!(%{org: :org_id, project: :project_id, environment: :env_id}, op.scope)

        ops().run(
          name,
          actor(call),
          Map.put(args, Atom.to_string(field), Map.fetch!(call, field)),
          opts
        )

      :error ->
        {:error, Error.new(:not_found, "unknown op #{name}")}
    end
  end

  @doc false
  # utils.metrics.monitors.list (26 §15.2): the org-level krm_monitors.list, narrowed to the invocation's env (a
  # script actor is authorized in its env only)
  def krm_monitors_list(call, args) do
    call = Map.update!(call, :capabilities, &Enum.uniq((&1 || []) ++ ["monitors:read"]))
    run_op("krm_monitors.list", call, Map.put(args, "env_id", call.env_id))
  end

  @doc """
  The `%Ket.Actor{kind: :script}` of an invocation: its capabilities are its scopes, its environment its only one.
  A scratch run (03 §22) acts as its caller (`via: :scratchpad`, the run id as request id).
  """
  def actor(%{scratch: %{actor: %Actor{} = a}}), do: a

  def actor(call) do
    %Actor{
      kind: :script,
      id: call.scv_id,
      org_id: call.org_id,
      on_behalf_of: call[:on_behalf_of],
      request_id: call[:request_id],
      scopes: call.capabilities,
      env_ids: [call.env_id]
    }
  end

  # a crashing handler must neither take the connection down nor leak its message (it can hold args)
  defp guard(call, fun) do
    case fun.() do
      {:ok, _} = ok ->
        ok

      {:error, %Error{} = e} ->
        error(e)

      other ->
        internal(
          call,
          "unexpected handler result #{inspect(other, limit: 2, printable_limit: 60)}"
        )
    end
  rescue
    e -> internal(call, Exception.format(:error, e, __STACKTRACE__))
  catch
    kind, reason -> internal(call, Exception.format(kind, reason, __STACKTRACE__))
  end

  # the crash report can quote arguments, so secret values of this invocation are scrubbed (03 §11)
  defp internal(call, detail) do
    Logger.error("bridge handler failed: #{Secrets.scrub(call.inv, detail)}")
    {:error, :upstream_error, "internal error", nil}
  end

  # %Ket.Error{} codes to the bridge codes of 03 §5.2; anything else is upstream_error without details
  @codes %{
    invalid_input: :invalid_input,
    invalid_id: :invalid_input,
    not_found: :not_found,
    conflict: :conflict,
    forbidden: :forbidden_capability,
    forbidden_capability: :forbidden_capability,
    unavailable: :unavailable,
    rate_limited: :rate_limited,
    quota_exceeded: :quota_exceeded,
    connector_error: :connector_error,
    deadline_exceeded: :deadline_exceeded,
    read_only_cached_hook: :read_only_cached_hook,
    # R-29 inference (03 §7): an unknown model, and an upstream failure with its status and provider
    unknown_model: :unknown_model,
    upstream_error: :upstream_error
  }

  # a gated write stored as an approval request (Ket.Ops.Approvals): refused like set_state's own gate, with the request
  defp error(%Error{code: :approval_required, message: msg, details: d}),
    do: {:error, :forbidden_capability, msg, Map.put(d || %{}, :reason, "approval_required")}

  defp error(%Error{code: code, message: msg, details: d}) do
    case Map.fetch(@codes, code) do
      {:ok, c} -> {:error, c, msg, if(d in [nil, %{}], do: nil, else: d)}
      :error -> {:error, :upstream_error, msg, nil}
    end
  end
end
