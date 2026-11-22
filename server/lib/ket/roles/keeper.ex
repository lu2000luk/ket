defmodule Ket.Roles.Keeper do
  @moduledoc """
  Brings a role subtree back after it gave up (01 §12). A role supervisor past its restart intensity exits
  `:shutdown` and, being `:transient`, stays down; every 5 s the keeper looks at `Ket.Supervisor`'s `{:role, r}`
  children and restarts a down one after a backoff of 5 s, 30 s, 2 min, 10 min. A role that is down again after
  5 restarts is `failed`: the keeper stops trying and `/_health/live` answers 503, and with
  `KET_STOP_ON_ROLE_FAILURE=true` (default) it stops the BEAM with exit status 1 so the container restart policy
  (compose `restart: unless-stopped`) or the orchestrator starts a fresh node. A role up for 10 min
  has its attempts reset. `POST /_admin/roles/<role>/restart` (`Ket.Roles.restart/2`) restarts a role at once and
  clears its state here.

  Options (tests): `:sup` (default `Ket.Supervisor`), `:name`, `:check_ms` (`:infinity` = tick only on `:tick`
  messages), `:backoff_ms` (list), `:max_attempts`, `:stable_ms`, `:on_failed` (0-arity fun run when a role is
  given up on; default `System.stop(1)` when the boot flag `stop_on_role_failure` is on, else nothing).
  """
  use GenServer
  require Logger

  @defaults [
    sup: Ket.Supervisor,
    check_ms: 5_000,
    backoff_ms: [5_000, 30_000, 120_000, 600_000],
    max_attempts: 5,
    stable_ms: 600_000
  ]

  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "Roles given up on; `[]` when the keeper does not run."
  @spec failed(GenServer.server()) :: [atom()]
  def failed(server \\ __MODULE__) do
    GenServer.call(server, :failed, 1_000)
  catch
    :exit, _ -> []
  end

  @doc "Forgets the attempts and the failed mark of `role` (after an explicit restart)."
  @spec reset(atom(), GenServer.server()) :: :ok
  def reset(role, server \\ __MODULE__), do: GenServer.cast(server, {:reset, role})

  @impl true
  def init(opts) do
    opts = Keyword.merge(@defaults ++ [on_failed: default_on_failed()], opts)
    s = %{opts: Map.new(opts), roles: %{}, failed: MapSet.new()}
    schedule(s)
    {:ok, s}
  end

  @impl true
  def handle_call(:failed, _from, s), do: {:reply, s.failed |> MapSet.to_list() |> Enum.sort(), s}

  @impl true
  def handle_cast({:reset, role}, s),
    do: {:noreply, %{s | roles: Map.delete(s.roles, role), failed: MapSet.delete(s.failed, role)}}

  @impl true
  def handle_info(:tick, s) do
    s = tick(s, System.monotonic_time(:millisecond))
    schedule(s)
    {:noreply, s}
  end

  def handle_info(_msg, s), do: {:noreply, s}

  defp schedule(%{opts: %{check_ms: :infinity}}), do: :ok
  defp schedule(%{opts: %{check_ms: ms}}), do: Process.send_after(self(), :tick, ms)

  defp tick(s, now) do
    children = Supervisor.which_children(s.opts.sup)
    Enum.reduce(children, s, fn child, s -> check(child, s, now) end)
  catch
    :exit, _ -> s
  end

  defp check({{:role, role}, pid, _, _}, s, now) do
    entry = Map.get(s.roles, role, %{attempts: 0, next_at: nil, up_since: nil})

    cond do
      is_pid(pid) ->
        %{put(s, role, up(entry, now, s.opts.stable_ms)) | failed: MapSet.delete(s.failed, role)}

      # the supervisor is restarting it itself
      pid == :restarting ->
        s

      MapSet.member?(s.failed, role) ->
        s

      true ->
        down(s, role, %{entry | up_since: nil}, now)
    end
  end

  defp check(_other, s, _now), do: s

  defp up(%{up_since: nil} = e, now, _stable), do: %{e | up_since: now, next_at: nil}

  defp up(e, now, stable) do
    if e.attempts > 0 and now - e.up_since >= stable, do: %{e | attempts: 0}, else: e
  end

  defp down(s, role, %{attempts: n} = e, _now) when n >= s.opts.max_attempts do
    Logger.error("role #{role} is still down after #{n} restarts; giving up (liveness now fails)")
    if s.opts.on_failed, do: s.opts.on_failed.()
    %{put(s, role, e) | failed: MapSet.put(s.failed, role)}
  end

  defp down(s, role, %{next_at: nil} = e, now) do
    delay = Enum.at(s.opts.backoff_ms, e.attempts, List.last(s.opts.backoff_ms))
    down(s, role, %{e | next_at: now + delay}, now)
  end

  defp down(s, role, e, now) when now >= e.next_at do
    Logger.warning("role #{role} is down; restarting it (attempt #{e.attempts + 1})")

    case Supervisor.restart_child(s.opts.sup, {:role, role}) do
      {:ok, _} ->
        :ok

      {:ok, _, _} ->
        :ok

      {:error, reason} ->
        Logger.error("role #{role} restart failed: #{inspect(reason, limit: 5)}")
    end

    put(s, role, %{e | attempts: e.attempts + 1, next_at: nil})
  end

  defp down(s, role, e, _now), do: put(s, role, e)

  defp default_on_failed do
    if Keyword.get(Application.get_env(:ket, :boot, []), :stop_on_role_failure, true),
      do: fn ->
        Logger.error("stopping the node so its restart policy starts a fresh one")
        System.stop(1)
      end
  end

  defp put(s, role, e), do: %{s | roles: Map.put(s.roles, role, e)}
end
