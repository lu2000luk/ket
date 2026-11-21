defmodule Ket.Scripts.Bridge.Dispatch do
  @moduledoc false
  # Authority checks and op execution, transport-free. Errors are `{:error, code, message, details | nil}` with
  # `code` one of the bridge codes of 03 §5.2.
  alias Ket.{Actor, Error}
  alias Ket.Scripts.Bridge.{Catalog, Handlers, Registry}
  alias Ket.Scripts.Runtime

  require Logger

  @inflight :ket_inflight
  @op ~r/\A[a-z][a-z0-9_]*(\.[a-z0-9_]+)*\z/
  @default_calls %{sync: 100, background: 100, durable: 1000}
  @request_path_calls 10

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
    :telemetry.span([:ket, :scripts, :bridge, :call], %{op: op}, fn ->
      result = execute(call, op, args)
      {result, %{op: op, status: status(result)}}
    end)
  end

  defp status({:ok, _}), do: :ok
  defp status({:error, code, _, _}), do: code

  defp execute(call, op, args) do
    # rejected calls count too, so a loop of bad calls hits the cap
    with :ok <- within_cap(call),
         :ok <- valid_op(op),
         {:ok, {cap, handler}} <- lookup(op),
         :ok <- allowed(call, cap),
         {:ok, args} <- object(args) do
      invoke(handler, call, args)
    end
  end

  @doc "Runs host-only `invocation.complete`."
  def complete(call, args) do
    with {:ok, args} <- object(args),
         do: guard(fn -> Handlers.invocation_complete(call, args) end)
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
    limit =
      call[:max_calls] ||
        if(call[:request_path],
          do: @request_path_calls,
          else: Map.fetch!(@default_calls, call.variant)
        )

    if Registry.count_call(call.inv) > limit,
      do: {:error, :quota_exceeded, "more than #{limit} bridge calls in this invocation", nil},
      else: :ok
  end

  defp object(args) when is_map(args), do: {:ok, args}
  defp object(_), do: {:error, :invalid_input, "args must be an object", nil}

  defp invoke({:unavailable, what}, _call, _args),
    do: {:error, :unavailable, "not available yet: " <> what, nil}

  defp invoke({:op, name}, call, args), do: guard(fn -> run_op(name, call, args) end)
  defp invoke({mod, fun}, call, args), do: guard(fn -> apply(mod, fun, [call, args]) end)

  # the Op's scope id is the invocation's, whatever the script sent (staging must never reach production)
  defp run_op(name, call, args) do
    case Ket.Ops.fetch(name) do
      {:ok, op} ->
        field = Map.fetch!(%{org: :org_id, project: :project_id, environment: :env_id}, op.scope)

        Ket.Ops.run(
          name,
          actor(call),
          Map.put(args, Atom.to_string(field), Map.fetch!(call, field))
        )

      :error ->
        {:error, Error.new(:not_found, "unknown op #{name}")}
    end
  end

  @doc "The `%Ket.Actor{kind: :script}` of an invocation: its capabilities are its scopes, its environment its only one."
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
  defp guard(fun) do
    case fun.() do
      {:ok, _} = ok ->
        ok

      {:error, %Error{} = e} ->
        error(e)

      other ->
        internal("unexpected handler result #{inspect(other, limit: 2, printable_limit: 60)}")
    end
  rescue
    e -> internal(Exception.format(:error, e, __STACKTRACE__))
  catch
    kind, reason -> internal(Exception.format(kind, reason, __STACKTRACE__))
  end

  defp internal(detail) do
    Logger.error("bridge handler failed: #{detail}")
    {:error, :upstream_error, "internal error", nil}
  end

  defp error(%Error{code: code, message: msg, details: d}) do
    details = if d in [nil, %{}], do: nil, else: d

    case code do
      c when c in [:invalid_input, :invalid_id] -> {:error, :invalid_input, msg, details}
      :not_found -> {:error, :not_found, msg, details}
      :conflict -> {:error, :conflict, msg, details}
      :forbidden -> {:error, :forbidden_capability, msg, details}
      :unavailable -> {:error, :unavailable, msg, details}
      _ -> {:error, :upstream_error, msg, nil}
    end
  end
end
