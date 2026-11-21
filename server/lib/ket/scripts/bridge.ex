defmodule Ket.Scripts.Bridge do
  @moduledoc """
  The bridge (03 §5): workerd's way back into Ket. A Bandit listener on the unix socket `<runtime_dir>/bridge.sock`
  (mode 0600 inside the 0700 runtime dir) serving HTTP/1.1 JSON (`Ket.Scripts.Bridge.Router`).

  Authority is `:ket_inflight` (written by `Ket.Scripts.Runtime.invoke/4`), plus the invocation's *context*, which the
  dispatcher registers with `put_context/2` before it invokes (`:ket_bridge_ctx`):

      %{env_id, project_id, org_id, scv_id,            # required: which environment this invocation may touch
        capabilities: ["kv:read", ...],                # the deployment's granted capabilities (default: none)
        variant: :sync | :background | :durable,       # default :sync
        request_path: boolean(), max_calls: pos_integer(),
        on_behalf_of: member_id | nil}                 # the deployer, for audit

  Every call needs a live invocation id (`ket-invocation`) whose row is `:running` and whose deadline has not
  passed, and a context. The op's capability (03 §5.4, see `Ket.Scripts.Bridge.Catalog`) must be covered by
  `capabilities`, and the per-invocation call cap (`quota_exceeded`) must not be used up. The environment comes from the
  context only, never from the call's arguments.

  Bundles: `GET /bridge/v1/bundle/<key>` serves `put_bundle/2` entries, or the module given as
  `config :ket, Ket.Scripts.Bridge, bundle_source: mod` (`fetch(key) :: {:ok, map} | :error`; #52 plugs its store in).

  Telemetry: `[:ket, :scripts, :bridge, :call, :start | :stop | :exception]` (meta `op`, `status` = `:ok` or the error
  code), `[:ket, :scripts, :bridge, :bundle]` (meta `key`, `found`), `[:ket, :scripts, :invocation, :complete]`
  (measurements `calls`, `us`, `logs`, `errors`; meta `inv`, `env_id`).
  """
  use Supervisor

  alias Ket.Scripts.Bridge.{Registry, Router}

  @doc "Starts the registry tables and the listener; `opts[:sock]` is the socket path."
  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Registers the context of invocation `inv` (see the moduledoc). Raises when a required key is missing."
  @spec put_context(String.t(), map()) :: :ok
  def put_context(inv, ctx), do: Registry.put_context(inv, ctx)

  @doc "Serves `bundle` (`%{mainModule, modules, limits?}`) for version `key`."
  @spec put_bundle(String.t(), map()) :: :ok
  def put_bundle(key, bundle), do: Registry.put_bundle(key, bundle)

  @impl true
  def init(opts) do
    sock = Keyword.fetch!(opts, :sock)
    File.rm(sock)

    Supervisor.init(
      [
        Registry,
        {Bandit, plug: Router, ip: {:local, sock}, port: 0, startup_log: false},
        # the listener is bound by now; Bandit creates the file with the process umask
        Supervisor.child_spec({Task, fn -> File.chmod!(sock, 0o600) end}, restart: :transient)
      ],
      strategy: :rest_for_one
    )
  end
end
