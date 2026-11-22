defmodule Ket.Crashes.Sinks.PagerDuty do
  @moduledoc """
  PagerDuty sink (06 §2.10): one Events API v2 event per alert, `trigger` (summary `"<short id> <title>"`,
  severity from the priority: 5 `critical`, 4 `error`, 3 `warning`, else `info`; source the environment, the issue
  link in `links` and `client_url`, the counts and release in `custom_details`) or `resolve` when the issue is
  resolved. `dedup_key` is the `iss_` id, so every trigger of an issue folds into one incident and the resolve
  closes it.

  Config: `routing_key` (the integration key; the caller resolves the rule's `routing_key_secret`), `region`
  (`"us"`, the default, or `"eu"`) or `url` (an explicit enqueue URL). `{:ok, %{status, dedup_key}}`.
  """

  alias Ket.Crashes.Sinks
  alias Ket.Error

  @urls %{
    "us" => "https://events.pagerduty.com/v2/enqueue",
    "eu" => "https://events.eu.pagerduty.com/v2/enqueue"
  }
  @routing_key ~r/\A[A-Za-z0-9_\-]{1,64}\z/

  @doc "Sends `alert` (`t:Ket.Crashes.Sinks.alert/0`) to the PagerDuty service of `config`."
  @spec deliver(map(), Sinks.alert(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def deliver(config, alert, opts \\ []) do
    with {:ok, key} <- routing_key(config),
         {:ok, url} <- url(config),
         {:ok, r} <- Sinks.post(url, body(key, alert), opts) do
      {:ok, %{status: r.status, dedup_key: alert.issue_id}}
    end
  end

  @doc "The Events API v2 body of `alert`."
  @spec body(String.t(), Sinks.alert()) :: map()
  def body(key, %{action: :resolve} = alert),
    do: %{routing_key: key, event_action: "resolve", dedup_key: alert.issue_id}

  def body(key, %{action: :trigger} = alert) do
    details =
      alert
      |> Map.take([
        :issue_id,
        :short_id,
        :level,
        :priority,
        :release,
        :occurrences,
        :users,
        :rule
      ])
      |> Map.reject(fn {_k, v} -> is_nil(v) end)

    payload =
      %{
        summary: Sinks.summary(alert),
        source: "ket" <> if(alert[:environment], do: " (#{alert.environment})", else: ""),
        severity: severity(alert[:priority]),
        component: alert[:culprit],
        group: alert[:release],
        class: alert[:level],
        timestamp: alert[:ts] && DateTime.to_iso8601(alert.ts),
        custom_details: details
      }
      |> Map.reject(fn {_k, v} -> is_nil(v) end)

    links = if alert[:url], do: [%{href: alert.url, text: "View issue in Ket"}], else: []

    body = %{
      routing_key: key,
      event_action: "trigger",
      dedup_key: alert.issue_id,
      payload: payload,
      links: links,
      client: "Ket"
    }

    if alert[:url], do: Map.put(body, :client_url, alert.url), else: body
  end

  defp severity(5), do: "critical"
  defp severity(4), do: "error"
  defp severity(3), do: "warning"
  defp severity(_), do: "info"

  defp routing_key(%{routing_key: k}) when is_binary(k) do
    if k =~ @routing_key,
      do: {:ok, k},
      else: {:error, Error.new(:invalid_input, "invalid PagerDuty routing key")}
  end

  defp routing_key(_),
    do: {:error, Error.new(:invalid_input, "a PagerDuty routing key is required")}

  defp url(%{url: url}) when is_binary(url), do: {:ok, url}

  defp url(config) do
    case Map.fetch(@urls, Map.get(config, :region) || "us") do
      {:ok, url} -> {:ok, url}
      :error -> {:error, Error.new(:invalid_input, "PagerDuty region must be us or eu")}
    end
  end
end
