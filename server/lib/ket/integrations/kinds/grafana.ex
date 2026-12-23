defmodule Ket.Integrations.Kinds.Grafana do
  @moduledoc """
  Kind `grafana` (12 §7.3, §7.4, R-30): Grafana both ways.

    * `alert_source`: the install's inbound endpoint is a Grafana Alerting webhook contact point, verified by
      `Ket.Webhooks.Verify` scheme `grafana` (HMAC-SHA256 of the body, or of `<ts>:<body>` when the install sets
      `timestamp_header`; `signature_header` defaults to `X-Grafana-Alerting-Signature`). Each element of
      `alerts[]` opens (firing) or resolves an incident of source `grafana` keyed by the install and its `fingerprint`, labels,
      annotations and links kept; `forward: true` routes new and resolved incidents through the scope's default
      alert routes. An env install also runs the env's
      `webhooks.receive:<install name>` handlers with `{source, status, incidents, raw}`.
    * `annotation_sink`, `annotation_source` (22 §21): chart annotations out, in or both ways, by the setting
      `annotations` (`push` by default). `Ket.Integrations.Annotations` decides what to write and
      `Ket.Integrations.AnnotationPull` reads Grafana every `poll_interval_s`; the calls to `/api/annotations` are
      here. The token needs the Editor role (`annotations:read|create|write|delete`).
    * `notification_channel`: through the Grafana IRM (or OnCall) formatted webhook in `irm_url`, as the
      `grafana_irm` kind sends it.
    * `dashboard_sink` (26 §17, #559): `Ket.Grafana` provisions the Ket Prometheus, Loki and Tempo data sources and
      pushes the generated dashboards into `folder` (default "Ket"), drift handled by `drift_policy`; `live_push`
      streams the `live_metrics` KRM series to Grafana Live. The token needs Editor on the folder (Admin to
      provision data sources). `ket_url` is Ket's URL as Grafana reaches it (default `KET_PUBLIC_URL`). `api/4` is
      the HTTP call `Ket.Grafana` makes.

  Incidents and handlers are `Ket.Integrations.AlertSource`. `config :ket, Ket.Integrations.Kinds.Grafana, allow_hosts: [...]` lets tests reach a fake.
  """
  @behaviour Ket.Integrations.Kind

  alias Ket.Integrations.{AlertSource, Annotations}
  alias Ket.Integrations.Kinds.Channels

  @timeout 10_000
  @header "^[A-Za-z0-9-]{1,100}$"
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
        "Grafana alerts in as incidents; chart annotations both ways; Ket data sources and generated dashboards pushed and kept in sync.",
      inbound: [scheme: :grafana],
      docs: "docs/admin/integrations/grafana.md"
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
          "description" => "Editor role (annotations:read, create, write and delete)",
          "writeOnly" => true,
          "maxLength" => 512
        },
        "dashboard_uid" => %{
          "type" => "string",
          "title" => "Dashboard UID",
          "description" => "Annotations on this dashboard only; empty: organization-wide",
          "pattern" => "^[A-Za-z0-9_-]{1,40}$"
        },
        "annotations" => %{
          "type" => "string",
          "title" => "Annotations",
          "description" =>
            "push: Ket to Grafana; pull: Grafana to Ket; both also carries edits and deletions back",
          "enum" => ["push", "pull", "both"],
          "default" => "push"
        },
        "annotation_kinds" => %{
          "type" => "array",
          "title" => "Kinds to push",
          "description" => "Default: every kind except ai_routing",
          "items" => %{"type" => "string", "enum" => Annotations.kinds()},
          "maxItems" => length(Annotations.kinds())
        },
        "annotation_tags" => %{
          "type" => "array",
          "title" => "Grafana tags to pull",
          "description" => "Annotations with any of them; empty: all",
          "items" => %{"type" => "string", "minLength" => 1, "maxLength" => 100},
          "maxItems" => 20
        },
        "poll_interval_s" => %{
          "type" => "integer",
          "title" => "Pull every (seconds)",
          "minimum" => 15,
          "maximum" => 86_400,
          "default" => 60
        },
        "annotation_window_days" => %{
          "type" => "integer",
          "title" => "Days the pull looks back",
          "description" => "Older edits in Grafana are seen only by a backfill",
          "minimum" => 1,
          "maximum" => 90,
          "default" => 7
        },
        "tags" => %{
          "type" => "array",
          "title" => "Extra tags on pushed annotations",
          "items" => %{"type" => "string", "minLength" => 1, "maxLength" => 100},
          "maxItems" => 20
        },
        "forward" => AlertSource.forward_property(),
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
    do: [
      "alert_source",
      "annotation_sink",
      "annotation_source",
      "notification_channel",
      "dashboard_sink"
    ]

  @impl true
  def validate(config, credentials) do
    if Annotations.pulls?(config) and
         not (present?(config["url"]) and present?(credentials["token"])),
       do:
         {:error,
          "pulling annotations reads Grafana's API: set the Grafana URL and a service account token (Editor role)"},
       else: :ok
  end

  defp present?(v), do: is_binary(v) and v != ""

  @impl true
  def poll_interval_s(config, credentials) do
    if Annotations.pulls?(config) and present?(config["url"]) and "token" in credentials,
      do: config["poll_interval_s"] || 60
  end

  @impl true
  def sync(install, run, opts), do: Annotations.sync(install, run, opts)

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
  Posts a one-off annotation (`Ket.Integrations.Annotations.annotate/3` payload: `time`, `time_end` in ms, `text`,
  `tags`) to the install's Grafana. `:ok` or `{:error, message}`.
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

  # --- annotations (22 §21) -----------------------------------------------------------------------------------------

  @doc """
  The annotations (not alert state changes) overlapping `from`..`to` (ms) that carry any of `tags` (`[]`: all), on the
  install's `dashboard_uid` when set, at most `limit`, latest end first.
  """
  @spec list_annotations(map(), integer(), integer(), [String.t()], pos_integer()) ::
          {:ok, [map()]} | {:error, String.t()}
  def list_annotations(install, from, to, tags, limit) do
    query =
      [from: from, to: to, type: "annotation", limit: limit]
      |> Kernel.++(
        if tags == [], do: [], else: [{:matchAny, true} | Enum.map(tags, &{:tags, &1})]
      )
      |> Kernel.++(dash_query(install))

    case annotations_api(install, "GET", "?" <> URI.encode_query(query), nil) do
      {:ok, items} when is_list(items) -> {:ok, Enum.filter(items, &item?/1)}
      {:ok, _} -> {:error, "Grafana did not answer with a list of annotations: check the URL"}
      error -> error
    end
  end

  defp dash_query(%{config: %{"dashboard_uid" => uid}}) when is_binary(uid) and uid != "",
    do: [dashboardUID: uid]

  defp dash_query(_install), do: []

  # a current item (an alert's has `alertId` > 0)
  defp item?(%{"id" => id, "time" => t} = i),
    do: id != nil and is_integer(t) and i["alertId"] in [nil, 0]

  defp item?(_i), do: false

  @doc "Annotation `gid`; `:gone` when Grafana says it does not exist."
  @spec get_annotation(map(), integer()) :: {:ok, map()} | :gone | {:error, String.t()}
  def get_annotation(install, gid) do
    case annotations_api(install, "GET", "/#{gid}", nil) do
      {:ok, %{"id" => _, "time" => _} = item} -> {:ok, item}
      {:ok, _} -> {:error, "Grafana did not answer with an annotation"}
      other -> other
    end
  end

  @doc "The newest annotation with `tag`, or nil."
  @spec find_annotation(map(), String.t()) :: {:ok, map() | nil} | {:error, String.t()}
  def find_annotation(install, tag) do
    query = URI.encode_query(tags: tag, type: "annotation", limit: 1)

    case annotations_api(install, "GET", "?" <> query, nil) do
      {:ok, [item | _]} -> {:ok, item}
      {:ok, _} -> {:ok, nil}
      :gone -> {:ok, nil}
      error -> error
    end
  end

  @doc "Creates an annotation from `Ket.Integrations.Annotations.content/2`; its Grafana id."
  @spec create_annotation(map(), map()) :: {:ok, integer()} | {:error, String.t()}
  def create_annotation(install, content) do
    body = put_some(api_body(content), "dashboardUID", install.config["dashboard_uid"])

    case annotations_api(install, "POST", "", body) do
      {:ok, %{"id" => id}} -> {:ok, id}
      {:ok, _} -> {:error, "Grafana did not return the annotation's id"}
      :gone -> {:error, "Grafana has no annotations API at this URL (HTTP 404)"}
      error -> error
    end
  end

  @doc "Changes the given fields of annotation `gid`."
  @spec patch_annotation(map(), integer(), map()) :: :ok | :gone | {:error, String.t()}
  def patch_annotation(install, gid, content) do
    with {:ok, _} <- annotations_api(install, "PATCH", "/#{gid}", api_body(content)), do: :ok
  end

  @doc "Deletes annotation `gid`; one already gone is fine."
  @spec delete_annotation(map(), integer()) :: :ok | {:error, String.t()}
  def delete_annotation(install, gid) do
    case annotations_api(install, "DELETE", "/#{gid}", nil) do
      {:error, _} = error -> error
      _ -> :ok
    end
  end

  # Grafana ignores a missing `timeEnd`: a moment is a range that ends at its start
  defp api_body(content) do
    Enum.reduce(content, %{}, fn
      {"at", [start, stop]}, acc -> Map.merge(acc, %{"time" => start, "timeEnd" => stop || start})
      {k, v}, acc -> Map.put(acc, k, v)
    end)
  end

  @doc "Where an annotation shows in Grafana: its dashboard (and panel) around its time, else Grafana itself."
  @spec annotation_url(map(), [integer() | nil], String.t() | nil, integer() | nil) :: String.t()
  def annotation_url(install, [start, stop], dash, panel) do
    base = String.trim_trailing(install.config["url"] || "", "/")

    if dash do
      pad = max(div((stop || start) - start, 5), 1_800_000)
      query = [from: start - pad, to: (stop || start) + pad]

      query =
        if is_integer(panel) and panel > 0, do: query ++ [viewPanel: panel], else: query

      "#{base}/d/#{URI.encode_www_form(dash)}?#{URI.encode_query(query)}"
    else
      base
    end
  end

  # `:gone` only when Grafana itself says so (a JSON 404), not a proxy's page
  defp annotations_api(install, method, path, body) do
    case api(install, method, "/api/annotations" <> path, body) do
      {:ok, s, body} when s in 200..299 ->
        {:ok, body}

      {:ok, 404, %{"message" => _}} ->
        :gone

      {:ok, s, _} when s in [401, 403] ->
        {:error, refused(s)}

      {:ok, s, %{"message" => m}} when is_binary(m) ->
        {:error, "Grafana answered HTTP #{s}: #{String.slice(m, 0, 200)}"}

      {:ok, s, _} ->
        {:error, "Grafana answered HTTP #{s}"}

      error ->
        error
    end
  end

  defp refused(s),
    do:
      "Grafana refused the token (HTTP #{s}): use a service account token with the Editor role " <>
        "(annotations:read, create, write and delete)"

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
        entries = AlertSource.entries(alerts, &incident_attrs(install, &1))
        {:ok, %{incidents: length(AlertSource.record(install, "grafana", entries, payload))}}

      _ ->
        {:error, "not a Grafana alert notification"}
    end
  end

  # --- alerts in ----------------------------------------------------------------------------------------------------

  @doc false
  # the incident fields of one Grafana alert (also the fixture tests' view of the mapping)
  def incident_attrs(install, a) do
    labels = AlertSource.strings(a["labels"])
    notes = AlertSource.strings(a["annotations"])

    links =
      for {k, l} <- @links,
          is_binary(a[k]) and a[k] != "",
          into: %{},
          do: {l, AlertSource.cut(a[k])}

    AlertSource.scoped(install, "grafana", %{
      dedup_key: "grafana:#{install.id}:#{AlertSource.fingerprint(a, labels)}",
      title: labels["alertname"] || notes["summary"] || "Grafana alert",
      summary: notes["summary"] || notes["description"] || a["valueString"],
      severity: AlertSource.severity(labels["severity"]),
      labels:
        labels
        |> Map.merge(Map.new(notes, fn {k, v} -> {"annotation." <> k, v} end))
        |> Map.merge(links)
    })
  end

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
        {:error, refused(s)}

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
