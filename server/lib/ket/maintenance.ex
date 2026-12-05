defmodule Ket.Maintenance do
  @moduledoc """
  Maintenance mode (13 §8.6), for the whole instance or per environment: a restore puts its scope in maintenance
  while it deletes and loads, and an operator can set it by hand (Ops `maintenance.get` / `maintenance.set`).

  The state is one row of `instance_settings` (key `_maintenance`, JSON `{instance, envs}`), so it survives restarts
  and an environment's own row being replaced by a restore; it is broadcast over `Ket.PubSub`, and every node keeps
  it in `:persistent_term` (`active?/0` is one lookup on the hot path). `KET_MAINTENANCE=1` starts a node in
  instance maintenance without storing it (restoring into a new instance with the server up).

    * **Instance**: the public listener answers `503 maintenance` (problem+json, `Retry-After: 60`) on every path
      but sign-in, `GET /api/v1/instance`, restore uploads and the Ops marked `maintenance_ok` (`KetWeb.PathDispatch`,
      `Ket.Ops`); this node's Oban queues pause (except `backups`, where the restore runs); the admin port is
      unaffected.
    * **Environment**: requests authenticated with that environment's keys and environment-scoped Ops answer 503;
      other environments run normally.
  """
  use Boundary, deps: [Ket.Analytics, Ket.Error, Ket.Repo], exports: []
  use GenServer

  import Ecto.Query, only: [from: 2]

  alias Ket.Analytics.Freeze

  require Logger

  @topic "ket:maintenance"
  @key {__MODULE__, :state}
  @row "_maintenance"
  @retry_after 60
  # the restore job runs on `backups`: pausing it would stop the restore that set maintenance
  @keep_running [:backups]

  @type info :: %{String.t() => String.t() | nil}
  @type state :: %{instance: info | nil, envs: %{String.t() => info}}

  @doc "Seconds a client is told to wait (`Retry-After`)."
  @spec retry_after() :: pos_integer
  def retry_after, do: @retry_after

  @doc "True when anything is in maintenance on this node (one `:persistent_term` lookup)."
  @spec active?() :: boolean
  def active?, do: :persistent_term.get(@key, nil) != nil

  @doc "This node's state: `%{instance: info | nil, envs: %{env_id => info}}`; info `%{by, reason, since}`."
  @spec state() :: state
  def state, do: :persistent_term.get(@key, nil) || empty()

  @doc "The instance maintenance info, or nil."
  @spec instance() :: info | nil
  def instance, do: state().instance

  @doc "The maintenance info of environment `env_id` (`env_…`), or nil."
  @spec env(String.t()) :: info | nil
  def env(env_id), do: Map.get(state().envs, env_id)

  @doc """
  `:ok`, or the `maintenance` error when the instance, or one of `env_ids` (`env_…`, nils ignored), is in
  maintenance on this node.
  """
  @spec check([String.t() | nil]) :: :ok | {:error, Ket.Error.t()}
  def check(env_ids) do
    if active?() do
      s = state()

      cond do
        s.instance ->
          {:error, error("the instance", s.instance)}

        id = Enum.find(env_ids, &(is_binary(&1) and Map.has_key?(s.envs, &1))) ->
          {:error, error("environment #{id}", s.envs[id])}

        true ->
          :ok
      end
    else
      :ok
    end
  end

  defp error(what, info),
    do:
      Ket.Error.new(:maintenance, "#{what} is in maintenance mode; retry later", %{
        retry_after: @retry_after,
        since: info["since"],
        reason: info["reason"]
      })

  @doc """
  Turns maintenance of `scope` (`:instance` or `{:env, "env_…"}`) on or off on every node; `by` names who asked
  (a member, `restore:rst_…`, `cli`), `reason` is shown in the dashboard banner. Stored first, so a node that
  starts later follows it.
  """
  @spec set(:instance | {:env, String.t()}, boolean, String.t(), String.t() | nil) ::
          {:ok, state} | {:error, Ket.Error.t()}
  def set(scope, on?, by, reason \\ nil) do
    info = %{
      "by" => by,
      "reason" => reason,
      "since" => DateTime.utc_now() |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601()
    }

    with {:ok, stored} <- stored(),
         next = change(stored, scope, if(on?, do: info)),
         :ok <- store(next) do
      next = merge_boot(next)
      apply_state(next)
      broadcast({:maintenance, next})
      Logger.warning("maintenance #{describe(scope)} #{if on?, do: "on", else: "off"} by #{by}")
      {:ok, next}
    end
  end

  defp describe(:instance), do: "of the instance"
  defp describe({:env, id}), do: "of #{id}"

  # keeps the since of a scope already on
  defp change(s, :instance, info), do: %{s | instance: if(info, do: s.instance || info)}

  defp change(s, {:env, id}, nil), do: %{s | envs: Map.delete(s.envs, id)}
  defp change(s, {:env, id}, info), do: %{s | envs: Map.put_new(s.envs, id, info)}

  defp empty, do: %{instance: nil, envs: %{}}

  @doc "The state stored in the app DB (`{:ok, state}`), whatever this node holds."
  @spec stored() :: {:ok, state} | {:error, Ket.Error.t()}
  def stored do
    case Ket.Repo.one(from(s in "instance_settings", where: s.key == @row, select: s.value)) do
      nil -> {:ok, empty()}
      json -> {:ok, decode(json)}
    end
  rescue
    e -> {:error, Ket.Error.new(:unavailable, "maintenance state: " <> Exception.message(e))}
  end

  defp decode(json) do
    case Jason.decode(json) do
      {:ok, %{} = m} ->
        %{instance: m["instance"], envs: if(is_map(m["envs"]), do: m["envs"], else: %{})}

      _ ->
        empty()
    end
  end

  defp store(%{instance: nil, envs: envs}) when envs == %{} do
    Ket.Repo.delete_all(from(s in "instance_settings", where: s.key == @row))
    :ok
  end

  defp store(s) do
    Ket.Repo.insert_all(
      "instance_settings",
      [%{key: @row, value: Jason.encode!(%{instance: s.instance, envs: s.envs})}],
      on_conflict: {:replace, [:value]},
      conflict_target: :key
    )

    :ok
  rescue
    e -> {:error, Ket.Error.new(:unavailable, "maintenance state: " <> Exception.message(e))}
  end

  defp broadcast(msg) do
    Phoenix.PubSub.broadcast_from(Ket.PubSub, self(), @topic, msg)
  rescue
    # no PubSub (a CLI process): the nodes load the row when they start
    ArgumentError -> :ok
  end

  # KET_MAINTENANCE=1 keeps this node in instance maintenance whatever is stored
  defp merge_boot(s) do
    if boot_maintenance?() and s.instance == nil,
      do: %{s | instance: %{"by" => "KET_MAINTENANCE", "reason" => nil, "since" => nil}},
      else: s
  end

  defp boot_maintenance?,
    do: System.get_env("KET_MAINTENANCE") in ["1", "true"]

  @doc false
  # this node: the flag, then its queues
  def apply_state(s) do
    before = :persistent_term.get(@key, nil)
    put_state(s, before)
    queues(s.instance != nil, before != nil and before.instance != nil)
    :ok
  end

  defp put_state(%{instance: nil, envs: envs}, before) when envs == %{} do
    if before != nil, do: :persistent_term.erase(@key)
  end

  defp put_state(s, _before), do: :persistent_term.put(@key, s)

  defp queues(true, false), do: each_queue(&Oban.pause_queue/2)
  defp queues(false, true), do: resume_queues()
  defp queues(_now, _before), do: :ok

  # the analytics write freeze pauses some of the same queues: they stay paused while it holds
  defp resume_queues do
    frozen = if Freeze.frozen?(), do: Freeze.queues(), else: []
    each_queue(&Oban.resume_queue/2, frozen)
  end

  # a node without Oban (no app DB, a CLI process) has nothing to pause
  defp each_queue(fun, skip \\ []) do
    queues =
      try do
        Keyword.keys(Oban.config(Oban).queues)
      rescue
        _ -> []
      catch
        :exit, _ -> []
      end

    for q <- queues, q not in @keep_running and q not in skip do
      try do
        fun.(Oban, queue: q, local_only: true)
      rescue
        _ -> :ok
      catch
        :exit, _ -> :ok
      end
    end

    :ok
  end

  # ---- server: one per node, follows the broadcasts and loads the stored state at start ----

  @doc false
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    Phoenix.PubSub.subscribe(Ket.PubSub, @topic)
    {:ok, opts, {:continue, :load}}
  end

  @impl true
  def handle_continue(:load, opts) do
    stored =
      if Keyword.get(opts, :load, true) do
        case stored() do
          {:ok, s} -> s
          # the app DB is away or not migrated yet: nothing stored until a broadcast says otherwise
          {:error, _} -> empty()
        end
      else
        empty()
      end

    apply_state(merge_boot(stored))
    {:noreply, opts}
  end

  @impl true
  def handle_info({:maintenance, s}, opts) do
    apply_state(merge_boot(s))
    {:noreply, opts}
  end

  def handle_info(_msg, opts), do: {:noreply, opts}
end
