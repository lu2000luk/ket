defmodule Ket.AI.Satisfaction.Writer do
  @moduledoc """
  The request-side half of satisfaction estimation (04 §13.3), one per `ai` node: the proxy hands every finished
  conversation request to `observe/1` (a cast, never blocking the request). Here:

    * a served response (`ok` / `client_aborted`) becomes its provisional estimate (`Estimator.provisional/4`),
      batched into `ai_satisfaction_estimates` every `flush_ms` (1 s);
    * a request with a parent message (the conversation's previous assistant message) closes that message's
      window: its follow-up features are batched into one `Jobs.Estimate` per env, scheduled `delay_s` (10 s) later
      so SDK signals sent before the next message are queryable. With `judge_sample` > 0 a sampled follow-up first
      goes to `Ket.AI.Satisfaction.Judge` in a task (texts in memory only, at most 16 at once; when full the window
      closes without a judge).

  Disabled envs (`enabled: false`) write nothing. A failed insert keeps its rows for the next flush, up to
  `max_rows` (50k; beyond that new rows are dropped). Also owns the settings cache table
  (`Ket.AI.Satisfaction.Settings`). Options (and `config :ket, Ket.AI.Satisfaction`): `conn`, `database`,
  `flush_ms`, `delay_s`, `max_rows`; `writer: false` in config leaves it out (tests start their own).
  """
  use GenServer
  require Logger

  alias Ket.AI.Satisfaction.{Estimator, Judge, Learn, Settings, Store}
  alias Ket.AI.Satisfaction.Jobs.Estimate

  @tasks Ket.AI.Satisfaction.Tasks
  @model_ttl_ms 60_000
  @defaults [flush_ms: 1_000, delay_s: 10, max_rows: 50_000]

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The children of an `ai` node: the judge task supervisor and the writer (unless `writer: false`)."
  def child_specs do
    if Keyword.get(Application.get_env(:ket, Ket.AI.Satisfaction, []), :writer, true),
      do: [{Task.Supervisor, name: @tasks, max_children: 16}, {__MODULE__, []}],
      else: []
  end

  @doc "Whether the writer runs on this node."
  def running?, do: Process.whereis(__MODULE__) != nil

  @doc """
  One finished conversation request (see `Estimator.provisional/4` for the keys, plus `parent_message_id`,
  `followup` (features or nil), `judge_texts` (nil unless sampled)).
  """
  @spec observe(map()) :: :ok
  def observe(obs) do
    case Process.whereis(__MODULE__) do
      nil -> :ok
      pid -> GenServer.cast(pid, {:observe, obs})
    end
  end

  @doc "Writes buffered rows and enqueues buffered window closes now (tests)."
  def flush, do: GenServer.call(__MODULE__, :flush, 30_000)

  @doc """
  Whether this follow-up is sampled for the judge (`judge_sample`, and bodies allowed by `log_mode`: `none` and
  `metadata` forbid sending content anywhere).
  shortcut: `log_mode` is the request's script/header override; the env log level joins with #79's settings.
  """
  @spec judge?(String.t(), String.t() | nil) :: boolean()
  def judge?(env_id, log_mode) do
    rate = Settings.cached(env_id)["judge_sample"]
    rate > 0 and log_mode not in ["none", "metadata"] and :rand.uniform() <= rate
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    Settings.init_table()

    cfg =
      Keyword.merge(
        @defaults,
        Keyword.merge(Application.get_env(:ket, Ket.AI.Satisfaction, []), opts)
      )

    Process.send_after(self(), :tick, cfg[:flush_ms])
    {:ok, %{cfg: cfg, rows: [], n: 0, closes: %{}, projects: %{}, models: %{}}}
  end

  @impl true
  def handle_cast({:observe, obs}, s) do
    settings = Settings.cached(obs.env_id)

    if settings["enabled"],
      do: {:noreply, s |> provisional(obs) |> close(obs)},
      else: {:noreply, s}
  end

  def handle_cast({:close, env_id, item}, s), do: {:noreply, add_close(s, env_id, item)}

  @impl true
  def handle_call(:flush, _from, s), do: {:reply, :ok, write(s)}

  @impl true
  def handle_info(:tick, s) do
    Process.send_after(self(), :tick, s.cfg[:flush_ms])
    {:noreply, write(s)}
  end

  def handle_info({:ai_satisfaction_settings, env_id}, s) do
    Settings.drop(env_id)
    {:noreply, s}
  end

  def handle_info(_msg, s), do: {:noreply, s}

  @impl true
  def terminate(_reason, s), do: write(s)

  defp provisional(s, %{message_id: m, status: st} = obs)
       when is_binary(m) and st in [:ok, :client_aborted] do
    {project_id, s} = project(s, obs.env_id)
    {model, s} = model(s, project_id)

    if s.n >= s.cfg[:max_rows] do
      s
    else
      row = Estimator.provisional(obs, project_id, model, Estimator.options(obs.env_id))
      %{s | rows: [row | s.rows], n: s.n + 1}
    end
  end

  defp provisional(s, _obs), do: s

  defp close(s, %{parent_message_id: p, followup: %{} = f} = obs) when is_binary(p) do
    item = %{"id" => p, "followup" => f}

    with {a, r, n} when is_binary(a) <- obs[:judge_texts],
         {:ok, _} <-
           Task.Supervisor.start_child(@tasks, fn -> judge(obs.env_id, item, {a, r, n}) end) do
      s
    else
      _ -> add_close(s, obs.env_id, item)
    end
  end

  defp close(s, _obs), do: s

  # in a task: the judge's answer joins the window close (a failed judge closes without one)
  defp judge(env_id, item, texts) do
    item =
      case Judge.run(env_id, texts) do
        {:ok, %{satisfaction: j}} -> Map.put(item, "judge", j)
        _ -> item
      end

    GenServer.cast(__MODULE__, {:close, env_id, item})
  end

  defp add_close(s, env_id, item),
    do: %{s | closes: Map.update(s.closes, env_id, [item], &[item | &1])}

  defp project(s, env_id) do
    case s.projects do
      %{^env_id => p} ->
        {p, s}

      _ ->
        p = with %{project_id: p} <- Ket.Tenancy.get_environment(env_id), do: p
        {p, %{s | projects: Map.put(s.projects, env_id, p)}}
    end
  end

  defp model(s, project_id) do
    now = System.monotonic_time(:millisecond)

    case s.models do
      %{^project_id => {m, exp}} when exp > now ->
        {m, s}

      _ ->
        m = Learn.current(project_id)
        {m, %{s | models: Map.put(s.models, project_id, {m, now + @model_ttl_ms})}}
    end
  end

  defp write(s) do
    s = insert(s)
    enqueue(s)
  end

  defp insert(%{rows: []} = s), do: s

  defp insert(s) do
    opts = Keyword.take(s.cfg, [:conn, :database])

    case Store.insert(Enum.reverse(s.rows), opts) do
      :ok ->
        %{s | rows: [], n: 0}

      {:error, reason} ->
        Logger.warning(
          "ket ai satisfaction: #{s.n} estimates not written yet: #{inspect(reason)}"
        )

        s
    end
  end

  defp enqueue(%{closes: c} = s) when map_size(c) == 0, do: s

  defp enqueue(s) do
    jobs =
      for {env_id, items} <- s.closes, chunk <- Enum.chunk_every(Enum.reverse(items), 200) do
        Estimate.new(%{"env_id" => env_id, "items" => chunk}, schedule_in: s.cfg[:delay_s])
      end

    try do
      Oban.insert_all(jobs)
      %{s | closes: %{}}
    rescue
      e ->
        Logger.warning("ket ai satisfaction: window closes not enqueued: #{Exception.message(e)}")
        s
    catch
      :exit, _ -> s
    end
  end
end
