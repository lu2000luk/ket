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

  Every call needs a live invocation id (`ket-invocation`) and a context: a `:running` row before its deadline
  (`invocation.complete` also up to the tail past it), or a `:finished` row (the invocation returned) up to
  `deadline + Ket.Scripts.Runtime.tail_ms/0`, for a sync hook's floating calls (03 §5.3). Killed rows take nothing. The op's capability (03 §5.4, see `Ket.Scripts.Bridge.Catalog`) must be covered by
  `capabilities`, and the per-invocation call cap (`quota_exceeded`) must not be used up. The environment comes from the
  context only, never from the call's arguments.

  Bundles: `GET /bridge/v1/bundle/<key>` serves `put_bundle/2` entries, then the module given as
  `config :ket, Ket.Scripts.Bridge, bundle_source: mod` (`fetch(key) :: {:ok, map} | :error`, tests), then the
  built versions' store (`Ket.Scripts.Bundles`, #52).

  Telemetry: `[:ket, :scripts, :bridge, :call, :start | :stop | :exception]` (meta `op`, `status` = `:ok` or the error
  code), `[:ket, :scripts, :bridge, :bundle]` (meta `key`, `found`), `[:ket, :scripts, :invocation, :complete]`
  (measurements `calls`, `us`, `logs`, `errors`; meta `inv`, `env_id`).
  """
  use Supervisor

  alias Ket.Scripts.Bridge.{Registry, Router, Secrets}

  @doc "Starts the registry tables and the listener; `opts[:sock]` is the socket path."
  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Registers the context of invocation `inv` (see the moduledoc). Raises when a required key is missing."
  @spec put_context(String.t(), map()) :: :ok
  def put_context(inv, ctx), do: Registry.put_context(inv, ctx)

  @doc """
  `term` with every secret value that reached invocation `inv` (`secrets.get`, `net.fetch` substitution and `sign`)
  replaced by `[secret:<name>]` (03 §11; values of at least 6 bytes, exact match). Captures and replay output (#57)
  go through it before storage.
  """
  @spec scrub(String.t(), term()) :: term()
  def scrub(inv, term), do: Secrets.scrub(inv, term)

  @doc "Serves `bundle` (`%{mainModule, modules, limits?}`) for version `key`."
  @spec put_bundle(String.t(), map()) :: :ok
  def put_bundle(key, bundle), do: Registry.put_bundle(key, bundle)

  @doc "Whether the bridge's tables exist on this node (in-BEAM Elixir hooks call ops through them)."
  @spec running?() :: boolean()
  def running?, do: :ets.whereis(:ket_bridge_calls) != :undefined

  @doc "Whether a bridge call of invocation `inv` returned an error."
  @spec failed?(String.t()) :: boolean()
  def failed?(inv), do: Registry.failed?(inv)

  @doc "Stops serving the `put_bundle/2` entry of `key`."
  @spec drop_bundle(String.t()) :: :ok
  def drop_bundle(key), do: Registry.drop_bundle(key)

  @impl true
  def init(opts) do
    sock = Keyword.fetch!(opts, :sock)
    bandit = [plug: Router, ip: {:local, sock}, port: 0, startup_log: false]

    Supervisor.init(
      [
        Registry,
        Supervisor.child_spec({Bandit, bandit},
          id: :listener,
          start: {__MODULE__, :listen, [bandit]}
        )
      ],
      strategy: :rest_for_one
    )
  end

  @doc false
  # on every (re)start: a closed unix socket leaves its file behind, which would make the bind fail
  # the socket path is the runtime dir chosen at boot (operator config or a private temp dir)
  # sobelow_skip ["Traversal.FileModule"]
  def listen(bandit) do
    {:local, sock} = bandit[:ip]
    File.rm(sock)

    with {:ok, pid} <- Bandit.start_link(bandit) do
      # bound now; Bandit creates the file with the process umask (the 0700 runtime dir covers the gap)
      File.chmod!(sock, 0o600)
      {:ok, pid}
    end
  end
end
