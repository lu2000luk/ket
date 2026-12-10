defmodule Ket.Live do
  @moduledoc """
  Live metric streaming for live boards (26 §16.1, #558).

    * **Registry.** A subscription is a member of the `:pg` group `{:ket_live, env_id, source, metric, spec}` (scope
      `Ket.Live.Scope`, seen by every node; `spec` from `Ket.Live.Spec`) and of `{:ket_live_env, env_id}` (the
      per-env cap). `Ket.Live.Server` on every node watches the scope (`:pg.monitor_scope/1`) and keeps an ETS index
      `{env_id, source, metric} → [{group, spec}]` plus a per-env count, so a group joined on any node is known
      everywhere and a dead subscriber's groups go with it.
    * **Fold.** `publish/2` takes the WAL entries ingest appends (`{:krm_sample, c}` from `Ket.Krm.Ingest`,
      `{:otel_metric, c}` and OTLP-mode `{:krm_sample, c}` from `Ket.Otel`). An env without subscriptions costs one
      ETS lookup; otherwise one lookup per metric name of the batch, and only matching points are folded (in the
      ingest process) into per-subscription partials (`Ket.Live.Agg`) that the node's server buffers.
    * **Tick.** Every `tick_ms` (1 s) while it buffers anything, a node sends its partials to every member of the
      group, wherever it runs: `{:ket_live, group, deltas}`. The subscriber merges the partials of all nodes
      (`Ket.Live.Agg.merge_deltas/2`) and draws them.

  Limits (26 §25): at most `max_per_env` (200) subscriptions per env across the cluster (two nodes admitting at the
  same instant may overshoot by one each), else `tail_limit`. Config `config :ket, #{inspect(__MODULE__)}`:
  `tick_ms`, `max_per_env`.
  """
  use Boundary, deps: [Ket.Error, Ket.ID, Ket.Krm.Sketch], exports: [Agg, Spec]

  alias Ket.Error
  alias Ket.Live.{Agg, Server, Spec}

  @scope Ket.Live.Scope
  @subs :ket_live_subs
  @stats :ket_live_stats
  @defaults [tick_ms: 1000, max_per_env: 200]

  @doc "The `:pg` scope and the per-node server; started on every node by `Ket.Application`."
  def child_spec(_) do
    children = [
      %{id: @scope, start: {:pg, :start_link, [@scope]}},
      %{id: Server, start: {Server, :start_link, [nil]}}
    ]

    %{
      id: __MODULE__.Supervisor,
      type: :supervisor,
      start: {Supervisor, :start_link, [children, [strategy: :rest_for_one]]}
    }
  end

  @doc false
  def config(name),
    do: Keyword.get(Application.get_env(:ket, __MODULE__, []), name, @defaults[name])

  @doc false
  def scope, do: @scope

  @doc """
  Subscribes the calling process to checked subscription `sub` (`Ket.Live.Spec.check/2`) of `env_id`: it receives
  `{:ket_live, group, deltas}` until `unsubscribe/1` or its exit. Returns the group (its key in those messages).
  """
  @spec subscribe(String.t(), Spec.t()) :: {:ok, tuple()} | {:error, Error.t()}
  def subscribe(env_id, %{source: source, metric: metric, spec: spec}) do
    group = {:ket_live, env_id, source, metric, spec}

    if length(:pg.get_members(@scope, {:ket_live_env, env_id})) >= config(:max_per_env) do
      {:error, Error.new(:tail_limit, "too many live subscriptions in this environment")}
    else
      :ok = :pg.join(@scope, {:ket_live_env, env_id}, self())
      :ok = :pg.join(@scope, group, self())
      {:ok, group}
    end
  end

  @doc "Ends one subscription of the calling process."
  @spec unsubscribe(tuple()) :: :ok
  def unsubscribe({:ket_live, env_id, _, _, _} = group) do
    :pg.leave(@scope, group, self())
    :pg.leave(@scope, {:ket_live_env, env_id}, self())
    :ok
  end

  @doc "True when `env_id` has a live subscription on some node (one ETS read)."
  @spec active?(String.t()) :: boolean()
  def active?(env_id) do
    case :ets.lookup(@subs, {:env, env_id}) do
      [{_, n}] -> n > 0
      [] -> false
    end
  rescue
    # the server is not running (a node shutting down, a test without it)
    ArgumentError -> false
  end

  @doc """
  Folds the metric points of ingest WAL entries into the env's live subscriptions. Without a subscription in the env
  it does nothing else than `active?/1`.
  """
  @spec publish(String.t(), list()) :: :ok
  def publish(env_id, entries) do
    if active?(env_id) do
      entries
      |> Enum.flat_map(&point/1)
      |> Enum.group_by(fn {source, metric, _p} -> {source, metric} end, &elem(&1, 2))
      |> Enum.each(fn {{source, metric}, points} -> fold(env_id, source, metric, points) end)
    end

    :ok
  rescue
    # runs after the WAL append: a restarting Ket.Live.Server (tables gone) must not fail a stored ingest
    ArgumentError -> :ok
  end

  defp fold(env_id, source, metric, points) do
    for {group, spec} <- lookup({env_id, source, metric}) do
      matched =
        Enum.filter(points, fn {_ts, _v, labels} -> Spec.matches?(spec.matchers, labels) end)

      if matched != [] do
        :ets.update_counter(@stats, :folded, length(matched), {:folded, 0})
        GenServer.cast(Server, {:fold, group, Agg.fold(matched, spec)})
      end
    end
  end

  defp lookup(key) do
    case :ets.lookup(@subs, key) do
      [{_, subs}] -> subs
      [] -> []
    end
  end

  @doc "Points this node folded since it started (the fan-out does no work without subscribers)."
  @spec folded() :: non_neg_integer()
  def folded do
    case :ets.lookup(@stats, :folded) do
      [{_, n}] -> n
      [] -> 0
    end
  rescue
    ArgumentError -> 0
  end

  # the live point of a WAL entry: `{source, metric, {ts_ms, value, labels}}`
  defp point({:krm_sample, %{metric: m, ts: ts, value: v, labels: labels, monitor_id: mid}}),
    do: [{"krm", m, {ts, v, Map.put(labels, "monitor", monitor(mid))}}]

  defp point({:otel_metric, %{name: m, ts: ts, kind: kind} = c}) do
    labels = Map.put(c[:attrs] || %{}, "service.name", c[:service_name] || "")

    case otel_value(kind, c) do
      nil -> []
      v -> [{"otel", m, {ts, v, labels}}]
    end
  end

  defp point(_entry), do: []

  defp monitor(<<_::128>> = mid), do: Ket.ID.encode("krm", mid)
  defp monitor(id), do: id

  # gauges and sums by value; histograms and summaries by their mean
  defp otel_value(kind, %{value: v}) when kind in ["gauge", "sum"] and is_number(v), do: v

  defp otel_value(_kind, %{count: n, sum: s}) when is_integer(n) and n > 0 and is_number(s),
    do: s / n

  defp otel_value(_kind, _c), do: nil
end
