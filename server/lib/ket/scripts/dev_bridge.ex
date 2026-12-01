defmodule Ket.Scripts.DevBridge do
  @moduledoc """
  `ket dev --remote` (03 §15.2, Op `scripts.dev_bridge`): one bridge op of a script running on a developer's machine,
  executed here against the environment's real data.

  The call runs exactly like a deployed invocation's (`Ket.Scripts.Bridge.Dispatch`: op catalog, capability check,
  per-hook allowlist, limits), under a synthetic invocation that lives only for the call: its capabilities are the
  local manifest's (`capabilities`, granted as `Ket.Scripts.Capabilities.grants/1` would), its hook allowlist the one
  of `hook` when given. In a production environment the call is read-only: write ops never run and come back as
  would-do entries (the `scripts.test` live-read mode, 03 §14.4). Development, staging and custom environments take
  writes. `secrets.get` is refused (plaintext never leaves the server through the CLI; `ket dev` reads secrets from
  `.env.local`); `net.fetch` substitutes secret refs here as usual, and the substituted values are masked in the
  reply body it returns. The local manifest is the invocation's `grants` too, so the fine-grained checks apply.
  Host-only ops (`batch`, `invocation.complete`) are refused; the CLI sends batches op by op.
  """
  alias Ket.Error
  alias Ket.Scripts.{Bridge, Capabilities, HookCatalog}
  alias Ket.Scripts.Bridge.Dispatch

  @inflight :ket_inflight
  @deadline_ms 10_000
  @refused ~w(batch invocation.complete secrets.get)

  @doc """
  Runs `op` with `args` for `target` (`%{org_id, project_id, env_id, env}`). `opts`: `capabilities` (the manifest
  map), `hook` (a hook id whose allowlist applies), `member_id` (on whose behalf). Returns `{:ok, %{ok, data |
  error, would_do, read_only}}` (a refused or failing op is `ok: false` with the bridge error) or `{:error, Error}`
  when the request itself is invalid.
  """
  @spec run(map(), String.t(), map(), map()) :: {:ok, map()} | {:error, Error.t()}
  def run(target, op, args, opts \\ %{}) do
    read_only = Ket.Tenancy.env_behaviour?(target.env, "bridge_read_only")

    with :ok <- allowed(op),
         :ok <- runtime(),
         {:ok, caps} <- caps(opts[:capabilities]),
         {:ok, allow} <- hook_ops(opts[:hook]) do
      inv = Ket.ID.generate("inv")

      ctx =
        %{
          env_id: target.env_id,
          project_id: target.project_id,
          org_id: target.org_id,
          scv_id: "scv_dev",
          capabilities: Capabilities.grants(caps),
          # the local manifest narrows the coarse permissions per connector, event, ... (03 §9.4)
          grants: caps,
          variant: :sync,
          on_behalf_of: opts[:member_id],
          hook: opts[:hook],
          ops_allowed: allow,
          depth: 0,
          chain: [],
          app_user: nil
        }
        |> then(&if(read_only, do: Map.put(&1, :test, test()), else: &1))

      try do
        :ok = Bridge.put_context(inv, ctx)
        deadline = System.monotonic_time(:millisecond) + @deadline_ms

        :ets.insert(
          @inflight,
          {inv, {:dev, 0}, "dev", deadline, "scv_dev:dev:" <> target.env_id, :running}
        )

        {:ok, reply(scrub(inv, call(inv, op, args)), drain(inv, []), read_only)}
      after
        :ets.delete(@inflight, inv)
      end
    end
  end

  defp call(inv, op, args) do
    with {:ok, call} <- Dispatch.authorize(inv), do: Dispatch.run(call, op, args)
  end

  # a secret net.fetch substituted never reaches the CLI, not even echoed back in the response body
  defp scrub(inv, {:ok, %{body_b64: b64} = data}) when is_binary(b64) do
    case Base.decode64(b64) do
      {:ok, body} -> {:ok, %{data | body_b64: Base.encode64(Bridge.scrub(inv, body))}}
      :error -> {:ok, data}
    end
  end

  defp scrub(_inv, res), do: res

  defp reply({:ok, data}, would_do, ro),
    do: %{ok: true, data: data, would_do: would_do, read_only: ro}

  defp reply({:error, code, msg, details}, would_do, ro),
    do: %{
      ok: false,
      error:
        Map.merge(%{code: code, message: msg}, if(details, do: %{details: details}, else: %{})),
      would_do: would_do,
      read_only: ro
    }

  defp drain(inv, acc) do
    receive do
      {:ket_would_do, ^inv, entry} -> drain(inv, [entry | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp test, do: %{mode: :live_read, mocks: %{}, sink: self()}

  defp allowed(op) when op in @refused,
    do: {:error, Error.new(:forbidden, "#{op} is not available through the dev bridge")}

  defp allowed(op) when is_binary(op), do: :ok

  defp runtime do
    if :ets.whereis(@inflight) == :undefined,
      do: {:error, Error.new(:unavailable, "the scripts runtime does not run on this node")},
      else: :ok
  end

  defp caps(caps) do
    case Capabilities.validate(caps && stringify(caps)) do
      {:ok, c} -> {:ok, c}
      {:error, msg} -> {:error, Error.new(:invalid_input, "capabilities: " <> msg)}
    end
  end

  defp stringify(%{} = m), do: Map.new(m, fn {k, v} -> {to_string(k), stringify(v)} end)
  defp stringify(l) when is_list(l), do: Enum.map(l, &stringify/1)
  defp stringify(v), do: v

  defp hook_ops(nil), do: {:ok, nil}

  defp hook_ops(hook) do
    with {:ok, parsed} <- HookCatalog.parse_id(hook),
         {:ok, family} <- family(parsed.family),
         %{} = v <- HookCatalog.variant(family, parsed.variant) do
      {:ok, v.ops_allowed}
    else
      {:error, %Error{}} = e -> e
      _ -> {:error, Error.new(:invalid_input, "unknown hook #{inspect(hook)}")}
    end
  end

  defp family(id) do
    case HookCatalog.family(id) do
      {:ok, f} -> {:ok, f}
      :error -> {:error, Error.new(:invalid_input, "unknown hook family #{id}")}
    end
  end
end
