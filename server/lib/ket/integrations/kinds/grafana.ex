defmodule Ket.Integrations.Kinds.Grafana do
  @moduledoc """
  Kind `grafana` (12 §7.3, §7.4, R-30): Grafana both ways.

    * `alert_source`: the install's inbound endpoint is a Grafana Alerting webhook contact point, verified by
      `Ket.Webhooks.Verify` scheme `grafana` (HMAC-SHA256 of the body, or of `<ts>:<body>` when the install sets
      `timestamp_header`; `signature_header` defaults to `X-Grafana-Alerting-Signature`). Each element of
      `alerts[]` opens (firing) or resolves an incident of source `grafana` keyed by its `fingerprint`, labels,
      annotations and links kept; `forward: true` routes new and resolved incidents through the scope's default
      alert routes (`Ket.AlertRules.forward_external/2`). An env install also runs the env's
      `webhooks.receive:<install name>` handlers with `{source, status, incidents, raw}`.
    * `annotation_sink`: `POST <url>/api/annotations` with a service account token (Editor, `annotations:create`),
      `{time, timeEnd?, tags: ["ket", <env>, <kind>, …], text, dashboardUID?}` for the event kinds in `events`
      (`Ket.Integrations.Annotations`).
    * `notification_channel`: through the Grafana IRM (or OnCall) formatted webhook in `irm_url`, as the
      `grafana_irm` kind sends it.
    * `dashboard_sink` (26 §17, #559): `Ket.Grafana` provisions the Ket Prometheus, Loki and Tempo data sources and
      pushes the generated dashboards into `folder` (default "Ket"), drift handled by `drift_policy`; `live_push`
      streams the `live_metrics` KRM series to Grafana Live. The token needs Editor on the folder (Admin to
      provision data sources). `ket_url` is Ket's URL as Grafana reaches it (default `KET_PUBLIC_URL`). `api/4` is
      the HTTP call `Ket.Grafana` makes.

  Ket.AlertRules depends on this context, so its functions are named at run time (as `ScriptJob` does with the
  script dispatcher). `config :ket, Ket.Integrations.Kinds.Grafana, allow_hosts: [...]` lets tests reach a fake.
  """
  @behaviour Ket.Integrations.Kind

  require Logger

  alias Ket.Integrations.Annotations
  alias Ket.Integrations.Kinds.Channels

  @timeout 10_000
  @max_alerts 200
  @max_labels 64
  @max_value 1000
  @header "^[A-Za-z0-9-]{1,100}$"
  @severities ~w(critical error warning info)
  @links %{
    "generatorURL" => "url.generator",
    "dashboardURL" => "url.dashboard",
    "panelURL" => "url.panel",
    "silenceURL" => "url.silence"
  }

  @impl true
  def meta,
    do: %{
      title: "Grafana",
      category: :observability,
      description:
        "Grafana alerts in as incidents; annotations out; Ket data sources and generated dashboards pushed and kept in sync.",
      inbound: [scheme: :grafana],
      docs: "docs/guides/integrations/grafana.md"
    }

  @impl true
  def config_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "url" =>
          Map.put(Channels.url("Grafana URL"), "examples", ["https://grafana.example.com"]),
        "token" => %{
          "type" => "string",
          "title" => "Service account token",
          "description" => "Editor role (annotations:create)",
          "writeOnly" => true,
          "maxLength" => 512
        },
        "dashboard_uid" => %{
          "type" => "string",
          "title" => "Dashboard UID",
          "description" => "Annotations on this dashboard only; empty: organization-wide",
          "pattern" => "^[A-Za-z0-9_-]{1,40}$"
        },
        "events" => %{
          "type" => "array",
          "title" => "Annotated events",
          "description" => "Default: all",
          "items" => %{"type" => "string", "enum" => Annotations.kinds()},
          "maxItems" => length(Annotations.kinds())
        },
        "tags" => %{
          "type" => "array",
          "title" => "Extra tags",
          "items" => %{"type" => "string", "minLength" => 1, "maxLength" => 100},
          "maxItems" => 20
        },
        "forward" => %{
          "type" => "boolean",
          "title" => "Notify through the default alert routes",
          "default" => false
        },
        "signature_header" => %{
          "type" => "string",
          "title" => "Signature header",
          "description" => "Default X-Grafana-Alerting-Signature",
          "pattern" => @header
        },
        "timestamp_header" => %{
          "type" => "string",
          "title" => "Timestamp header",
          "description" => "Set when the contact point signs <timestamp>:<body>",
          "pattern" => @header
        },
        "folder" => %{
          "type" => "string",
          "title" => "Dashboard folder",
          "description" => "Created when missing",
          "default" => "Ket",
          "minLength" => 1,
          "maxLength" => 100
        },
        "ket_url" =>
          Map.merge(Channels.url("Ket URL as Grafana reaches it"), %{
            "description" => "Default: KET_PUBLIC_URL"
          }),
        "drift_policy" => %{
          "type" => "string",
          "title" => "When a generated dashboard was edited in Grafana",
          "enum" => ["overwrite", "keep_theirs", "copy"],
          "default" => "overwrite"
        },
        "live_push" => %{
          "type" => "boolean",
          "title" => "Grafana Live push",
          "description" => "Sends the live metrics every second and adds streaming panels",
          "default" => false
        },
        "live_metrics" => %{
          "type" => "array",
          "title" => "Live metrics",
          "description" => "KRM metric names; default CPU, memory and network",
          "items" => %{"type" => "string", "pattern" => "^[a-z][a-z0-9_.]{0,199}$"},
          "maxItems" => 20
        },
        "irm_url" => Channels.secret_url("Grafana IRM formatted webhook URL"),
        "irm_token" => %{
          "type" => "string",
          "title" => "Grafana IRM token",
          "writeOnly" => true,
          "maxLength" => 512
        }
      }
    }

  @impl true
  def capabilities,
    do: ["alert_source", "annotation_sink", "notification_channel", "dashboard_sink"]

  @impl true
  def test(install, _opts) do
    cond do
      configured?(install) ->
        with :ok <- check(install), do: {:ok, %{grafana: "reachable", annotations: true}}

      "annotation_sink" in (install.provides || []) ->
        {:error, "annotations need the Grafana URL and a service account token"}

      true ->
        {:ok, %{inbound: true}}
    end
  end

  @impl true
  def health(install, _opts), do: if(configured?(install), do: check(install), else: :skip)

  @doc """
  Posts one annotation (`Ket.Integrations.Annotations` payload: `time`, `time_end` in ms, `text`, `tags`) to the
  install's Grafana. `:ok` or `{:error, message}`.
  """
  @impl true
  def annotate(install, ann, _opts) do
    if configured?(install) do
      body =
        %{
          "time" => ann["time"],
          "tags" => Enum.uniq((ann["tags"] || []) ++ (install.config["tags"] || [])),
          "text" => ann["text"]
        }
        |> put_some("timeEnd", ann["time_end"])
        |> put_some("dashboardUID", install.config["dashboard_uid"])

      with {:ok, _} <- request(install, "POST", "/api/annotations", Jason.encode!(body)), do: :ok
    else
      {:error, "annotations need the Grafana URL and a service account token"}
    end
  end

  @impl true
  def deliver(install, msg, _opts) do
    case install.credentials["irm_url"] do
      url when is_binary(url) ->
        Channels.deliver(
          "grafana_irm",
          %{install | config: %{"url" => url}, credentials: irm_token(install)},
          msg
        )

      _ ->
        {:error, "notifications need the Grafana IRM webhook URL"}
    end
  end

  @impl true
  def receive(install, %{body: body}, _opts) do
    case Jason.decode(body) do
      {:ok, %{"alerts" => alerts} = payload} when is_list(alerts) ->
        rules = alert_rules()

        incidents =
          alerts
          |> Enum.take(@max_alerts)
          |> Enum.filter(&is_map/1)
          |> Enum.map(&incident(rules, install, &1))
          |> Enum.reject(&is_nil/1)

        scripts(install, payload, incidents)
        {:ok, %{incidents: length(incidents)}}

      _ ->
        {:error, "not a Grafana alert notification"}
    end
  end

  # --- alerts in ----------------------------------------------------------------------------------------------------

  @doc false
  # the incident fields of one Grafana alert (also the fixture tests' view of the mapping)
  def incident_attrs(install, a) do
    labels = strings(a["labels"])
    notes = strings(a["annotations"])

    links =
      for {k, l} <- @links, is_binary(a[k]) and a[k] != "", into: %{}, do: {l, cut(a[k])}

    %{
      source: "grafana",
      org_id: install.org_id,
      project_id: install.project_id,
      env_id: install.env_id,
      integration_id: install.id,
      dedup_key: "grafana:" <> fingerprint(a, labels),
      title: labels["alertname"] || notes["summary"] || "Grafana alert",
      summary: notes["summary"] || notes["description"] || a["valueString"],
      severity: severity(labels["severity"]),
      labels:
        labels
        |> Map.merge(Map.new(notes, fn {k, v} -> {"annotation." <> k, v} end))
        |> Map.merge(links)
        |> Map.put("grafana", install.name)
        |> Enum.take(@max_labels)
        |> Map.new()
    }
  end

  defp incident(rules, install, a) do
    attrs = incident_attrs(install, a)
    forward? = install.config["forward"] == true

    if a["status"] == "resolved" do
      closed = rules.close_external(install.org_id, "grafana", attrs.dedup_key)
      if forward?, do: Enum.each(closed, &rules.forward_external(&1, :resolved))
      List.first(closed) && view(List.first(closed), "resolved")
    else
      attrs |> rules.open_external() |> opened(rules, forward?)
    end
  end

  # a new incident counts 1; a repeat of an open one counts up and is not sent again
  defp opened({:ok, inc}, rules, forward?) do
    if forward? and inc.value == 1.0, do: rules.forward_external(inc, :firing)
    view(inc, "firing")
  end

  defp opened(_error, _rules, _forward?), do: nil

  defp view(inc, status),
    do: %{
      "id" => inc.id,
      "status" => status,
      "title" => inc.title,
      "severity" => inc.severity,
      "dedup_key" => inc.dedup_key,
      "labels" => inc.labels
    }

  defp fingerprint(%{"fingerprint" => f}, _labels) when is_binary(f) and f != "", do: cut(f)

  defp fingerprint(_a, labels),
    do:
      :sha256
      |> :crypto.hash(labels |> Enum.sort() |> Enum.map(&Tuple.to_list/1) |> Jason.encode!())
      |> Base.encode16(case: :lower)
      |> binary_part(0, 16)

  defp severity(s) when is_binary(s) do
    s = String.downcase(s)

    cond do
      s in @severities -> s
      s in ~w(page high fatal) -> "critical"
      s in ~w(warn medium) -> "warning"
      s in ~w(low none) -> "info"
      true -> "error"
    end
  end

  defp severity(_s), do: "error"

  # a Ket script reacts through the env's `webhooks.receive:<name>` handlers; best effort, never a retry of the
  # incidents (they are recorded already)
  defp scripts(%{env_id: nil}, _payload, _incidents), do: :ok

  defp scripts(install, payload, incidents) do
    body =
      Jason.encode!(%{
        source: "grafana",
        status: payload["status"],
        incidents: incidents,
        raw: payload
      })

    ctx = fn ->
      %{
        webhook: %{
          id: install.id,
          name: install.name,
          receivedAt: DateTime.to_iso8601(DateTime.utc_now()),
          headers: %{"content-type" => "application/json"},
          body: body,
          verified: "integration:" <> install.id
        },
        invocation: %{attempt: 1}
      }
    end

    dispatch = Module.concat(["Ket", "Scripts", "Dispatch"])

    try do
      dispatch.run_job(install.env_id, "webhooks.receive:" <> install.name, ctx,
        trigger_id: "grafana:" <> install.id
      )
    rescue
      e -> Logger.warning("grafana alert handlers failed: #{Exception.message(e)}")
    catch
      _, _ -> :ok
    end

    :ok
  end

  # Ket.AlertRules depends on Ket.Integrations: named at run time
  defp alert_rules, do: Module.concat(["Ket", "AlertRules"])

  defp strings(%{} = m) do
    for {k, v} <- m, is_binary(k), v != nil, into: %{} do
      {cut(k), cut(if(is_binary(v), do: v, else: Jason.encode!(v)))}
    end
  end

  defp strings(_m), do: %{}

  defp cut(s), do: String.slice(s, 0, @max_value)

  # --- HTTP ---------------------------------------------------------------------------------------------------------

  defp configured?(install),
    do: is_binary(install.config["url"]) and is_binary(install.credentials["token"])

  defp check(install) do
    case request(install, "GET", "/api/annotations?limit=1", "") do
      {:ok, _} -> :ok
      error -> error
    end
  end

  defp irm_token(install) do
    case install.credentials["irm_token"] do
      t when is_binary(t) -> %{"token" => t}
      _ -> %{}
    end
  end

  @doc """
  One call to the install's Grafana HTTP API (`Ket.Grafana`): `body` a map (sent as JSON), iodata or nil, `type`
  its content type. `{:ok, status, decoded}` for any HTTP status (the body decoded from JSON when it is, else the
  raw text), `{:error, message}` without the URL and token, or a transport failure.
  """
  @spec api(map(), String.t(), String.t(), term(), String.t()) ::
          {:ok, pos_integer(), term()} | {:error, String.t()}
  def api(install, method, path, body, type \\ "application/json") do
    if configured?(install) do
      payload = if is_map(body) or is_list(body), do: Jason.encode!(body), else: body || ""

      case call(install, method, path, payload, type) do
        {:ok, %{status: s, body: b}} -> {:ok, s, decode(b)}
        error -> transport(error)
      end
    else
      {:error, "the Grafana URL and a service account token are not set"}
    end
  end

  defp decode(b) when is_binary(b) do
    case Jason.decode(b) do
      {:ok, v} -> v
      _ -> b
    end
  end

  defp decode(b), do: b

  defp transport({:error, {:blocked, r}}), do: {:error, "blocked target (#{r})"}
  defp transport({:error, r}) when is_atom(r), do: {:error, Atom.to_string(r)}
  defp transport(_), do: {:error, "request failed"}

  defp call(install, method, path, body, type) do
    url = String.trim_trailing(install.config["url"], "/") <> path

    headers = [
      {"content-type", type},
      {"accept", "application/json"},
      {"authorization", "Bearer " <> install.credentials["token"]}
    ]

    opts = [
      timeout: @timeout,
      allow_private: true,
      allow_hosts: Keyword.get(Application.get_env(:ket, __MODULE__, []), :allow_hosts, [])
    ]

    Ket.Egress.request(method, url, headers, body, opts)
  end

  defp request(install, method, path, body) do
    case call(install, method, path, body, "application/json") do
      {:ok, %{status: s} = resp} when s in 200..299 ->
        {:ok, resp}

      {:ok, %{status: s}} when s in [401, 403] ->
        {:error, "Grafana refused the token (HTTP #{s})"}

      {:ok, %{status: s}} ->
        {:error, "HTTP #{s}"}

      {:error, {:blocked, r}} ->
        {:error, "blocked target (#{r})"}

      {:error, r} when is_atom(r) ->
        {:error, Atom.to_string(r)}

      {:error, _} ->
        {:error, "request failed"}
    end
  end

  defp put_some(m, _k, nil), do: m
  defp put_some(m, k, v), do: Map.put(m, k, v)
end
