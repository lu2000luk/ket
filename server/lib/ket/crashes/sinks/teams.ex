defmodule Ket.Crashes.Sinks.Teams do
  @moduledoc """
  Microsoft Teams sink (06 §2.10, `msteams`): posts an Adaptive Card (schema 1.4) to a Teams **Workflows** webhook
  (the "Post to a channel when a webhook request is received" flow; Office 365 connector webhooks are retired), as
  the `{"type": "message", "attachments": [{"contentType": "application/vnd.microsoft.card.adaptive", ...}]}`
  envelope the flow expects. A trigger card shows the summary, the level, priority, release, environment, counts
  and rule as facts and a "View issue" button; a resolve card says the issue was resolved. Workflows answers
  `202 Accepted`.

  Config: `url` (the flow's HTTP POST URL; it carries its own signature, so treat it as a secret).
  """

  alias Ket.Crashes.Sinks
  alias Ket.Error

  @doc "Sends `alert` (`t:Ket.Crashes.Sinks.alert/0`) to the Teams Workflows webhook of `config`."
  @spec deliver(map(), Sinks.alert(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def deliver(config, alert, opts \\ [])

  def deliver(%{url: url}, alert, opts) when is_binary(url) do
    with {:ok, r} <- Sinks.post(url, body(alert), opts), do: {:ok, %{status: r.status}}
  end

  def deliver(_config, _alert, _opts),
    do: {:error, Error.new(:invalid_input, "a Teams Workflows webhook url is required")}

  @doc "The message body of `alert`."
  @spec body(Sinks.alert()) :: map()
  def body(alert) do
    %{
      type: "message",
      attachments: [
        %{
          contentType: "application/vnd.microsoft.card.adaptive",
          contentUrl: nil,
          content: card(alert)
        }
      ]
    }
  end

  defp card(alert) do
    {heading, color} =
      case alert.action do
        :resolve -> {"Resolved: " <> Sinks.summary(alert), "good"}
        :trigger -> {Sinks.summary(alert), color(alert[:priority])}
      end

    body =
      [
        %{
          type: "TextBlock",
          text: text(heading),
          weight: "bolder",
          size: "medium",
          wrap: true,
          color: color
        },
        alert[:culprit] &&
          %{type: "TextBlock", text: text(alert.culprit), isSubtle: true, wrap: true},
        %{type: "FactSet", facts: facts(alert)}
      ]
      |> Enum.reject(&is_nil/1)

    actions =
      if alert[:url],
        do: [%{type: "Action.OpenUrl", title: "View issue", url: alert.url}],
        else: []

    %{
      "$schema": "http://adaptivecards.io/schemas/adaptive-card.json",
      type: "AdaptiveCard",
      version: "1.4",
      body: body,
      actions: actions
    }
  end

  defp facts(alert) do
    for {key, title} <- [
          level: "Level",
          priority: "Priority",
          release: "Release",
          environment: "Environment",
          occurrences: "Occurrences",
          users: "Users",
          rule: "Rule"
        ],
        v <- [alert[key]],
        v != nil,
        do: %{title: title, value: text(to_string(v))}
  end

  # crash text comes from the SDK: break Markdown link syntax so a client cannot plant a phishing link in the card
  defp text(s), do: String.replace(s, "](", "]​(")

  defp color(p) when p in [4, 5], do: "attention"
  defp color(3), do: "warning"
  defp color(_), do: "default"
end
