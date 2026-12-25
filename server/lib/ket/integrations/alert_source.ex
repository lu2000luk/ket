defmodule Ket.Integrations.AlertSource do
  @moduledoc """
  What every `alert_source` kind shares (12 §4.7): `record/4` turns the alerts of one inbound request into incidents
  of the source and runs the env's script handlers.

    * `{:firing, attrs}` opens an incident, or counts one more occurrence on the open one with the same `dedup_key`;
      `{:resolved, attrs}` resolves it; `{:quiet, attrs}` resolves it without notifying (a planned maintenance).
    * `forward: true` in the install's config sends new and resolved incidents through the scope's default alert
      routes (`Ket.AlertRules.forward_external/2`).
    * An env install runs the env's `webhooks.receive:<install name>` handlers with
      `{source, status, incidents, raw}`; a failing handler never undoes the incidents.

  Ket.AlertRules depends on this context, so its functions are named at run time (as `ScriptJob` does with the script
  dispatcher).
  """
  require Logger

  alias Ket.Integrations.Kind

  @severities ~w(critical error warning info)
  @max_alerts 200
  @max_labels 64
  @max_value 1000

  @type entry :: {:firing | :resolved | :quiet, map()}

  @doc """
  Records `entries` (at most 200) of `source` for `inst` and hands `raw` to the env's handlers. `attrs` are
  `dedup_key`, `title`, and optional `summary`, `severity`, `labels`. Returns the incidents it changed as
  `%{"id", "status", "title", "severity", "dedup_key", "labels"}`.
  """
  @spec record(Kind.install(), String.t(), [entry()], map()) :: [map()]
  def record(inst, source, entries, raw) do
    incidents =
      entries
      |> Enum.take(@max_alerts)
      |> Enum.map(fn {state, attrs} -> one(state, inst, source, scoped(inst, source, attrs)) end)
      |> Enum.reject(&is_nil/1)

    handlers(inst, source, incidents, raw)
    incidents
  end

  @doc "The incident attributes of `attrs` with the source, scope and install filled in and the labels bounded."
  @spec scoped(Kind.install(), String.t(), map()) :: map()
  def scoped(inst, source, attrs) do
    Map.merge(attrs, %{
      source: source,
      org_id: inst.org_id,
      project_id: inst.project_id,
      env_id: inst.env_id,
      integration_id: inst.id,
      labels:
        (attrs[:labels] || %{})
        |> Map.put(source, inst.name)
        |> Enum.take(@max_labels)
        |> Map.new()
    })
  end

  defp one(:firing, inst, _source, attrs) do
    case alert_rules().open_external(attrs) do
      {:ok, inc} ->
        # a new incident counts 1; a repeat of an open one counts up and is not sent again
        if forward?(inst) and inc.value == 1.0, do: alert_rules().forward_external(inc, :firing)
        view(inc, "firing")

      _ ->
        nil
    end
  end

  defp one(state, inst, source, attrs) do
    closed = alert_rules().close_external(inst.org_id, source, attrs.dedup_key)

    if state == :resolved and forward?(inst),
      do: Enum.each(closed, &alert_rules().forward_external(&1, :resolved))

    closed |> List.first() |> view("resolved")
  end

  @doc "The entries of an Alertmanager-shaped `alerts` list (Grafana sends the same), `attrs` giving each one's fields."
  @spec entries([term()], (map() -> map())) :: [{:firing | :resolved, map()}]
  def entries(alerts, attrs) do
    for a <- alerts, is_map(a), do: {state(a), attrs.(a)}
  end

  defp state(%{"status" => "resolved"}), do: :resolved
  defp state(_alert), do: :firing

  @doc """
  Resolves the firing incidents of `inst` for which `done?` is true (a source whose own API says the alert is over),
  forwarded like the others. Returns how many.
  """
  @spec settle(Kind.install(), (struct() -> boolean())) :: non_neg_integer()
  def settle(inst, done?) do
    closed = alert_rules().settle_external(inst.id, done?)
    if forward?(inst), do: Enum.each(closed, &alert_rules().forward_external(&1, :resolved))
    length(closed)
  end

  defp forward?(inst), do: inst.config["forward"] == true

  defp view(nil, _status), do: nil

  defp view(inc, status),
    do: %{
      "id" => inc.id,
      "status" => status,
      "title" => inc.title,
      "severity" => inc.severity,
      "dedup_key" => inc.dedup_key,
      "labels" => inc.labels
    }

  @doc "The Ket severity of another tool's: its own names, the usual synonyms, else `error`."
  @spec severity(term()) :: String.t()
  def severity(s) when is_binary(s) do
    s = String.downcase(s)

    cond do
      s in @severities -> s
      s in ~w(page high fatal emergency alert) -> "critical"
      s in ~w(warn medium moderate) -> "warning"
      s in ~w(low none notice debug) -> "info"
      true -> "error"
    end
  end

  def severity(_s), do: "error"

  @doc "The severity setting shared by sources whose payload has none."
  @spec severity_property(String.t()) :: map()
  def severity_property(default),
    do: %{
      "type" => "string",
      "title" => "Severity",
      "enum" => @severities,
      "default" => default
    }

  @doc "The `forward` setting of an alert source."
  @spec forward_property() :: map()
  def forward_property,
    do: %{
      "type" => "boolean",
      "title" => "Notify through the default alert routes",
      "default" => false
    }

  @doc "A map with string keys and values, each at most 1000 characters (other values as JSON)."
  @spec strings(term()) :: %{String.t() => String.t()}
  def strings(%{} = m) do
    for {k, v} <- m, is_binary(k), v != nil, into: %{} do
      {cut(k), cut(if(is_binary(v), do: v, else: Jason.encode!(v)))}
    end
  end

  def strings(_m), do: %{}

  @doc "The first 1000 characters of `s`."
  @spec cut(String.t()) :: String.t()
  def cut(s), do: String.slice(s, 0, @max_value)

  @doc "The key of an alert: its own `fingerprint`, else a hash of its labels."
  @spec fingerprint(map(), map()) :: String.t()
  def fingerprint(%{"fingerprint" => f}, _labels) when is_binary(f) and f != "", do: cut(f)

  def fingerprint(_a, labels),
    do:
      :sha256
      |> :crypto.hash(labels |> Enum.sort() |> Enum.map(&Tuple.to_list/1) |> Jason.encode!())
      |> Base.encode16(case: :lower)
      |> binary_part(0, 16)

  # a Ket script reacts through the env's `webhooks.receive:<name>` handlers; best effort, never a retry of the
  # incidents (they are recorded already)
  defp handlers(%{env_id: nil}, _source, _incidents, _raw), do: :ok

  defp handlers(inst, source, incidents, raw) do
    body =
      Jason.encode!(%{
        source: source,
        status: status(raw, incidents),
        incidents: incidents,
        raw: raw
      })

    ctx = fn ->
      %{
        webhook: %{
          id: inst.id,
          name: inst.name,
          receivedAt: DateTime.to_iso8601(DateTime.utc_now()),
          headers: %{"content-type" => "application/json"},
          body: body,
          verified: "integration:" <> inst.id
        },
        invocation: %{attempt: 1}
      }
    end

    dispatch = Module.concat(["Ket", "Scripts", "Dispatch"])

    try do
      dispatch.run_job(inst.env_id, "webhooks.receive:" <> inst.name, ctx,
        trigger_id: source <> ":" <> inst.id
      )
    rescue
      e -> Logger.warning("#{source} alert handlers failed: #{Exception.message(e)}")
    catch
      _, _ -> :ok
    end

    :ok
  end

  # Grafana and Alertmanager say it themselves; else what happened to the incidents
  defp status(%{"status" => s}, _incidents) when is_binary(s), do: s
  defp status(_raw, [%{"status" => s} | _]), do: s
  defp status(_raw, []), do: nil

  # Ket.AlertRules depends on Ket.Integrations: named at run time
  defp alert_rules, do: Module.concat(["Ket", "AlertRules"])
end
