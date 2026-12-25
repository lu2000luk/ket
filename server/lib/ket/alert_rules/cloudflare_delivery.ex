defmodule Ket.AlertRules.CloudflareDelivery do
  @moduledoc """
  The alert metric `cloudflare.delivery` (28 §9, §15.4, #581): how many Cloudflare deliveries into an environment are
  silent, failing or were taken out of a worker by a deploy (`Ket.Cloudflare.Delivery`), read from the app DB and
  evaluated by the #232 engine. The filter `state` picks others (`waiting`, `ok`); `kind` is `destination` or
  `logpush_job`, whose `signal` is its dataset.
  """
  alias Ket.AlertRules.{Metrics, Rule}
  alias Ket.Cloudflare.Delivery

  @labels ~w(kind name signal state)

  @doc "The entry of the alert metric catalog."
  @spec catalog() :: [map()]
  def catalog,
    do: [
      %{
        key: "cloudflare.delivery",
        title: "Cloudflare delivery silent or failing",
        unit: "count",
        scope: "env",
        kind: "threshold",
        source: "cloudflare_delivery",
        aggregations: ["count"],
        default: "count",
        filters: @labels,
        group_by: @labels,
        description:
          "Cloudflare destinations and Logpush jobs that stopped delivering, that Cloudflare reports errors for, or whose export a " <>
            "deploy removed (filter state for other states)"
      }
    ]

  @doc "True for `cloudflare.delivery`: a group that is gone reads as 0."
  @spec zero?(String.t()) :: boolean()
  def zero?(key), do: key == "cloudflare.delivery"

  @doc "The rule's value per group at `now`: `{:ok, [{labels, value}]}`."
  @spec values(Rule.t(), [map()], DateTime.t()) :: {:ok, [{map(), float()}]}
  def values(%Rule{} = rule, envs, now) do
    {state, filters} = Map.pop(rule.filters || %{}, "state")

    rows =
      for r <- Delivery.rows(Enum.map(envs, & &1.id), now),
          labels = %{"kind" => r.kind, "name" => r.name, "signal" => r.signal, "state" => r.state},
          Enum.all?(filters, fn {k, v} -> glob?(v, labels[k]) end) do
        hit? = if state, do: glob?(state, r.state), else: r.state in Delivery.bad()
        env = if Metrics.by_env?(rule), do: %{"env" => r.env_id}, else: %{}
        {Map.merge(env, Map.take(labels, rule.group_by || [])), if(hit?, do: 1.0, else: 0.0)}
      end

    {:ok,
     rows
     |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
     |> Enum.map(fn {labels, vs} -> {labels, Enum.sum(vs)} end)}
  end

  defp glob?(glob, value), do: Regex.match?(Metrics.glob_regex(glob), to_string(value || ""))
end
