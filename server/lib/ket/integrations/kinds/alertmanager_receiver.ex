defmodule Ket.Integrations.Kinds.AlertmanagerReceiver do
  @moduledoc """
  Kind `alertmanager_receiver` (12 §10.3, #247): a Prometheus Alertmanager `webhook_config` receiver. The install's
  inbound URL takes the version 4 payload with `Authorization: Bearer <secret>`; each element of `alerts[]` opens
  (firing) or resolves an incident of source `alertmanager` keyed by the install and its `fingerprint` (a hash
  of the labels, which two separate Alertmanagers can share), so the replicas of a highly available Alertmanager,
  posting to one install, report the same incident. Labels, annotations and links are kept. The way out is the
  `alertmanager` channel. The `prometheus` kind takes the same requests (`receive/3`).
  """
  @behaviour Ket.Integrations.Kind

  alias Ket.Integrations.AlertSource

  @impl true
  def meta,
    do: %{
      title: "Alertmanager receiver",
      category: :observability,
      description: "Prometheus Alertmanager notifications in as incidents.",
      inbound: [scheme: :bearer],
      docs: "docs/admin/integrations/alertmanager.md"
    }

  @impl true
  def config_schema,
    do: %{
      "type" => "object",
      "properties" => %{"forward" => AlertSource.forward_property()}
    }

  @impl true
  def capabilities, do: ["alert_source"]

  @impl true
  def test(_inst, _opts), do: {:ok, %{inbound: true}}

  @impl true
  def health(_inst, _opts), do: :skip

  @impl true
  def receive(inst, %{body: body}, _opts) do
    case Jason.decode(body) do
      {:ok, %{"version" => "4", "alerts" => alerts} = payload} when is_list(alerts) ->
        entries = AlertSource.entries(alerts, &attrs(inst, &1, payload))
        {:ok, %{incidents: length(AlertSource.record(inst, "alertmanager", entries, payload))}}

      {:ok, %{"alerts" => _, "version" => v}} ->
        {:error, "Alertmanager payload version #{inspect(v)} is not supported (4 is)"}

      _ ->
        {:error, "not an Alertmanager notification"}
    end
  end

  defp attrs(inst, a, payload) do
    labels = AlertSource.strings(a["labels"])
    notes = AlertSource.strings(a["annotations"])

    links =
      AlertSource.strings(%{
        "url.generator" => a["generatorURL"],
        "url.alertmanager" => payload["externalURL"]
      })

    %{
      dedup_key: "alertmanager:#{inst.id}:#{AlertSource.fingerprint(a, labels)}",
      title: labels["alertname"] || notes["summary"] || "Alertmanager alert",
      summary: notes["summary"] || notes["description"] || notes["message"],
      severity: AlertSource.severity(labels["severity"]),
      labels:
        labels
        |> Map.merge(Map.new(notes, fn {k, v} -> {"annotation." <> k, v} end))
        |> Map.merge(links)
    }
  end
end
