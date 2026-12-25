defmodule Ket.AlertRules.Cloudflare do
  @moduledoc """
  The Cloudflare metrics of ops alert rules (28 §15.4), evaluated by the #232 engine like every threshold metric. The
  worker series themselves are KRM series, so `krm.metric` reads them unchanged; these are what it cannot say:

    * `cloudflare.exceptions` (env): worker exceptions per minute of the window, by script, counted from the spans,
      logs, Logpush batches or Tail Worker rows Ket received (`Ket.Cloudflare.Events.exceptions/3`).
      Logpush rows arrive minutes after their events: use windows of 15 minutes and more for them;
    * `cloudflare.security` (env): security events per minute of the window, by action, source and zone, from the
      `firewall_events` Logpush rows (`Ket.Cloudflare.Events.security/3`);
    * `cloudflare.error_ratio` (env): failed requests over requests of tracked workers in the window, two
      `krm.metric` increases (`cloudflare.worker.errors` / `cloudflare.worker.requests`); 0 without requests, no data
      without series. Cloudflare publishes minutes late and Ket reads them every 5 minutes: use windows of 10 minutes
      and more;
    * `cloudflare.cron` (env): cron triggers of tracked workers whose last expected run did not come within
      `KET_CLOUDFLARE_CRON_GRACE_S` (`Ket.Cloudflare.Crons`), read from the platform monitors, whatever the window.

  `cloudflare.exceptions` and `cloudflare.security` also aggregate as `count` (the window's total). Filters and
  group-by keys are fixed per metric; values take `*` globs.
  """
  alias Ket.AlertRules.{Krm, Metrics, Rule}
  alias Ket.Cloudflare.{Events, Monitors}

  @catalog [
    %{
      key: "cloudflare.exceptions",
      title: "Worker exceptions",
      unit: "count",
      aggregations: ["per_minute", "count"],
      default: "per_minute",
      filters: ["script"],
      group_by: ["script"],
      zero: true,
      description:
        "Uncaught exceptions of Cloudflare Workers, from their traces, logs, Logpush or a Tail Worker. " <>
          "Logpush arrives minutes late: use a window_s of 900 or more"
    },
    %{
      key: "cloudflare.security",
      title: "Cloudflare security events",
      unit: "count",
      aggregations: ["per_minute", "count"],
      default: "per_minute",
      filters: ["action", "source", "zone"],
      group_by: ["action", "source", "zone"],
      zero: true,
      description:
        "Requests Cloudflare blocked, challenged or logged, from firewall event Logpush. It arrives minutes " <>
          "late: use a window_s of 900 or more"
    },
    %{
      key: "cloudflare.error_ratio",
      title: "Worker error ratio",
      unit: "ratio",
      aggregations: ["ratio"],
      default: "ratio",
      filters: ["script", "monitor"],
      group_by: ["script", "monitor"],
      description: "Failed requests over all requests (0..1) of tracked Cloudflare Workers"
    },
    %{
      key: "cloudflare.cron",
      title: "Worker cron runs missed",
      unit: "count",
      aggregations: ["count"],
      default: "count",
      filters: ["script", "cron"],
      group_by: ["script", "cron"],
      zero: true,
      description:
        "Cron triggers of tracked Cloudflare Workers whose last expected run did not come in time"
    }
  ]

  @doc "The Cloudflare entries of the alert metric catalog."
  @spec catalog() :: [map()]
  def catalog do
    for m <- @catalog,
        do:
          m
          |> Map.drop([:zero])
          |> Map.merge(%{kind: "threshold", source: "cloudflare", scope: "env"})
  end

  @doc "True when a missing group of `key` reads as 0."
  @spec zero?(String.t()) :: boolean()
  def zero?(key), do: Enum.any?(@catalog, &(&1.key == key and &1[:zero]))

  @doc "The rule's value per group at `now`: `{:ok, [{labels, value}]}`. `opts` as `Ket.AlertRules.Krm.values/4`."
  @spec values(Rule.t(), [map()], DateTime.t(), keyword()) ::
          {:ok, [{map(), float() | nil}]} | {:error, term()}
  def values(%Rule{metric: "cloudflare.error_ratio"} = rule, envs, now, opts) do
    with {:ok, requests} <- increase(rule, "cloudflare.worker.requests", envs, now, opts),
         {:ok, errors} <- increase(rule, "cloudflare.worker.errors", envs, now, opts) do
      errors = Map.new(errors)

      {:ok, Enum.map(requests, fn {labels, n} -> {labels, ratio(errors[labels], n)} end)}
    end
  end

  def values(%Rule{metric: "cloudflare.cron"} = rule, envs, _now, _opts) do
    rows =
      for env <- envs,
          {{"worker", _, script}, %{state: state} = m} when state != "retired" <-
            Monitors.index(env.id),
          cron <- m.platform_ref["crons"] || [],
          labels = %{"script" => script, "cron" => cron["cron"]},
          do: {labels, if(cron["status"] == "missed", do: 1, else: 0), env.id}

    {:ok,
     rows
     |> Enum.flat_map(fn {labels, n, env_id} -> rows(rule, env_id, [{labels, n}]) end)
     |> fold(1)}
  end

  def values(%Rule{} = rule, envs, now, opts) do
    to = DateTime.to_unix(now, :millisecond)
    range = {to - rule.window_s * 1000, to}
    per = if rule.aggregation == "count", do: 1, else: rule.window_s / 60

    envs
    |> Enum.reduce_while({:ok, []}, fn env, {:ok, acc} ->
      case events(rule.metric, env.id, range, opts) do
        {:ok, events} -> {:cont, {:ok, acc ++ rows(rule, env.id, events)}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, rows} -> {:ok, fold(rows, per)}
      error -> error
    end
  end

  defp ratio(_errors, nil), do: nil
  defp ratio(_errors, n) when n <= 0, do: 0.0
  defp ratio(errors, n), do: min((errors || 0.0) / n, 1.0)

  defp increase(rule, metric, envs, now, opts) do
    filters = Map.new(rule.filters || %{}, fn {k, v} -> {label_key(k), v} end)

    krm = %{
      rule
      | metric: "krm.metric",
        aggregation: "increase",
        filters: Map.put(filters, "metric", metric),
        group_by: Enum.map(rule.group_by || [], &label_key/1)
    }

    with {:ok, rows} <- Krm.values(krm, envs, now, opts),
         do: {:ok, Enum.map(rows, fn {labels, v} -> {Map.new(labels, &group_key/1), v} end)}
  end

  defp label_key("script"), do: "cloudflare.script"
  defp label_key(k), do: k

  defp group_key({"cloudflare.script", v}), do: {"script", v}
  defp group_key(kv), do: kv

  defp events("cloudflare.exceptions", env_id, range, opts) do
    with {:ok, scripts} <- Events.exceptions(env_id, range, opts),
         do: {:ok, for({script, n} <- scripts, do: {%{"script" => script}, n})}
  end

  defp events("cloudflare.security", env_id, range, opts) do
    with {:ok, events} <- Events.security(env_id, range, opts),
         do:
           {:ok,
            for(
              e <- events,
              do: {%{"action" => e.action, "source" => e.source, "zone" => e.zone}, e.count}
            )}
  end

  defp rows(rule, env_id, events) do
    base = if Metrics.by_env?(rule), do: %{"env" => env_id}, else: %{}

    for {labels, n} <- events,
        matches?(labels, rule.filters || %{}),
        do: {Map.merge(base, Map.take(labels, rule.group_by || [])), n}
  end

  defp fold(rows, per) do
    rows
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.map(fn {labels, ns} -> {labels, Enum.sum(ns) / per} end)
  end

  defp matches?(labels, filters),
    do: Enum.all?(filters, fn {k, v} -> Regex.match?(Metrics.glob_regex(v), labels[k] || "") end)
end
