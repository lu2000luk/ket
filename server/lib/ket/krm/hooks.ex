defmodule Ket.Krm.Hooks do
  @moduledoc """
  The KRM hook families (26 §15.3, R-36 role trigger): `krm.statusChanged` (a monitor went online, degraded,
  offline or disabled), `krm.checkChanged` (a health check of a monitor's newest status report turned up or down)
  and `krm.configApplied` (an agent acked or rejected a config version). They fire after the change commits, from
  `Ket.Krm.set_state/3`, `Ket.Krm.status_report/2` and `Ket.Krm.config_ack/2`; never on the ingest path (26 §15.3).

  Both ids run off the caller's process: the plain id (its handlers inline, fail mode `log`) and `.background`.
  Nothing is dispatched when the env has no handler of either. The ctx carries `monitor` (id, name, state, labels,
  os, arch, hostname, agent version) and the change.
  """
  require Logger

  alias Ket.Krm.Monitor
  alias Ket.Scripts.Dispatch

  @families ~w(krm.statusChanged krm.checkChanged krm.configApplied)
  # a flapping agent must not fan out unbounded hook tasks from one status report
  @max_checks_per_report 50

  @doc "The family ids."
  def families, do: @families

  @doc "A monitor's state change (`change`: `from`, `to`, `reason`)."
  @spec status_changed(Monitor.t(), map()) :: :ok
  def status_changed(%Monitor{} = m, change) do
    fire(m.env_id, "krm.statusChanged", "#{m.id}:state:#{change.to}:#{now()}", fn ->
      %{
        "monitor" => view(%{m | state: change.to}),
        "state" => change.to,
        "previous" => change.from,
        "reason" => change[:reason]
      }
    end)
  end

  @doc "An acked or rejected config version."
  @spec config_applied(Monitor.t(), integer(), boolean(), String.t() | nil) :: :ok
  def config_applied(%Monitor{} = m, version, ok, error) do
    fire(m.env_id, "krm.configApplied", "#{m.id}:config:#{version}:#{ok}:#{now()}", fn ->
      %{"monitor" => view(m), "version" => version, "ok" => ok, "error" => error}
    end)
  end

  @doc """
  Fires `krm.checkChanged` for every check of `new` (a status report's `inventory.checks`) whose `up` differs from
  `old`'s; a check first seen fires only when it is down. At most 50 per report; the rest are logged. `[map()]` of `%{"name", "kind", "up", "message"}`
  (`up` a boolean, or `state` `"up"`/`"down"`).
  """
  @spec checks_changed(Monitor.t(), term(), term()) :: :ok
  def checks_changed(%Monitor{} = m, old, new) do
    before = Map.new(checks(old), &{&1["name"], &1["up"]})

    # a check new to the report counts as having been up, so only one that starts down fires
    changed = Enum.filter(checks(new), &(Map.get(before, &1["name"], true) != &1["up"]))
    {fired, dropped} = Enum.split(changed, @max_checks_per_report)

    if dropped != [],
      do:
        Logger.warning(
          "krm hooks: #{length(dropped)} krm.checkChanged over the per-report cap not fired"
        )

    for c <- fired do
      fire(m.env_id, "krm.checkChanged", "#{m.id}:check:#{c["name"]}:#{c["up"]}:#{now()}", fn ->
        %{"monitor" => view(m), "check" => Map.put(c, "previous", Map.get(before, c["name"]))}
      end)
    end

    :ok
  end

  @doc false
  # normalized checks of an inventory: a name and a boolean `up`; anything else is dropped
  def checks(inventory) when is_map(inventory) do
    inventory["checks"]
    |> List.wrap()
    |> Enum.flat_map(fn
      %{"name" => name} = c when is_binary(name) ->
        case up(c) do
          nil ->
            []

          up ->
            [
              %{
                "name" => name,
                "kind" => c["kind"],
                "up" => up,
                "message" => c["message"] || c["error"]
              }
            ]
        end

      _ ->
        []
    end)
  end

  def checks(_), do: []

  defp up(%{"up" => up}) when is_boolean(up), do: up
  defp up(%{"up" => n}) when n in [0, 1], do: n == 1
  defp up(%{"state" => "up"}), do: true
  defp up(%{"state" => "down"}), do: false
  defp up(_), do: nil

  defp fire(env_id, family, trigger, ctx_fun) do
    if Dispatch.handlers(env_id, family) != [] or
         Dispatch.handlers(env_id, family <> ".background") != [] do
      ctx = Map.put(ctx_fun.(), "user", nil)

      Task.start(fn ->
        run(env_id, family, ctx, trigger_id: trigger, inline: true)
        run(env_id, family <> ".background", ctx, trigger_id: trigger)
      end)
    end

    :ok
  rescue
    # a hook must never fail the state change it reports (the registry is not running on every node role)
    e ->
      Logger.warning("krm hooks: #{family} not dispatched: #{Exception.message(e)}")
      :ok
  end

  defp run(env_id, id, ctx, opts) do
    Dispatch.run(env_id, id, fn -> ctx end, opts)
  rescue
    e -> Logger.warning("krm hooks: #{id} failed: #{Exception.message(e)}")
  end

  @doc false
  def view(%Monitor{} = m) do
    %{
      "id" => m.id,
      "name" => m.name,
      "state" => m.state,
      "labels" => m.labels || %{},
      "os" => m.os,
      "arch" => m.arch,
      "hostname" => m.hostname,
      "version" => m.agent_version,
      "lastSeenAt" => m.last_seen_at && DateTime.to_unix(m.last_seen_at, :millisecond)
    }
  end

  defp now, do: System.os_time(:millisecond)
end
