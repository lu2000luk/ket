defmodule Ket.Crashes.Janitor do
  @moduledoc """
  Edge role child (the spool is per node on local disk, so an Oban job on a `jobs` node could not see it): owns
  the `Ket.Crashes.Settings`, `Ket.Crashes.Grouping.Rules` and `Ket.Crashes.AlertRules` cache tables and clears an
  entry on their change messages, the crash pipeline's known-issue and storm tables (`Ket.Crashes.Pipeline`) and the
  alert counters (`Ket.Crashes.Alerts`), and runs `Ket.Crashes.Spool.sweep/1`, `Ket.Crashes.Pipeline.sweep/0`,
  `Ket.Crashes.Alerts.sweep/0` and `Ket.Crashes.Attachments.sweep_partial/0` at start and then every `interval_ms`
  (default 10 min, `config :ket, Ket.Crashes.Janitor, interval_ms:`). Since #89 the pipeline uploads spooled
  attachments and deletes them, so the spool sweep only removes files whose upload failed (or whose crash never
  reached the pipeline); the partial sweep removes objects of uploads killed mid-write.
  """
  use GenServer

  alias Ket.Crashes.{AlertRules, Alerts, Attachments, Pipeline, Settings, Spool}
  alias Ket.Crashes.Grouping.Rules

  @interval_ms 600_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_) do
    Settings.create()
    Rules.create()
    Pipeline.create()
    AlertRules.create()
    Alerts.create()
    :ok = Phoenix.PubSub.subscribe(Ket.PubSub, Settings.topic())
    :ok = Phoenix.PubSub.subscribe(Ket.PubSub, Rules.topic())
    :ok = Phoenix.PubSub.subscribe(Ket.PubSub, AlertRules.topic())
    send(self(), :sweep)
    {:ok, nil}
  end

  @impl true
  def handle_info(:sweep, state) do
    Spool.sweep()
    Pipeline.sweep()
    Alerts.sweep()
    Attachments.sweep_partial()
    interval = Keyword.get(Application.get_env(:ket, __MODULE__, []), :interval_ms, @interval_ms)
    Process.send_after(self(), :sweep, interval)
    {:noreply, state}
  end

  # the alert snapshot carries the crash.report invocation filter from the crash settings
  def handle_info({:crash_settings, env_id}, state) do
    Settings.invalidate(env_id)
    AlertRules.invalidate(env_id)
    {:noreply, state}
  end

  def handle_info({:crash_alert_rules, env_id}, state) do
    AlertRules.invalidate(env_id)
    {:noreply, state}
  end

  def handle_info({:crash_grouping, env_id}, state) do
    Rules.invalidate(env_id)
    {:noreply, state}
  end
end
