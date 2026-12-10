defmodule Ket.Railway.Deploys do
  @moduledoc """
  Deploy events of tracked Railway services (27 §16 idea 1, #573).

  **Sources.** Railway's project webhook (`register/2` creates it with `notificationRuleCreate`, pointed at the
  install's inbound endpoint, `receive/2` parses its deliveries) and the poller's fallback (`observed/4`: the
  `instances` stream already reads each service's latest deployment, so a status change seen there is an event with
  no extra API call). Railway does not sign webhooks: the rule sends `Authorization: Bearer <secret>` as a custom
  header and the endpoint's `bearer` scheme checks it, so a missing or wrong secret is a 401 at the edge.

  **One event per deployment and status.** The deploy's annotation (`kind` `deploy`, `source_ref`
  `railway:<deployment id>`) records the last status in its tags, so Railway's retries and the poller seeing what
  a webhook already delivered change nothing. A new status updates the annotation ("Deploy api 3f2a1c9 succeeded"),
  queues the webhook event `railway.deploy_changed` (plus `railway.deploy_failed` for FAILED / CRASHED, the alert
  metric, and `railway.deploy_succeeded` for SUCCESS, its recovery) and fires the hook `railway.deployChanged`
  (sync and `.background`), all in the Ket env the service maps to. Events of untracked services are ignored.
  This is the hook's only source (the #565 instances-stream trigger became this fallback when the two met): its
  ctx carries the `deployment` object of #573 and the flat fields of #565 (`service`, `deploymentId`, `status`,
  `previous`, `previousDeploymentId`, `commit`, `author`, `message`, `branch`), where `previous` is the
  service's status before (the poller's cursor or the deploy's last recorded status).

  Payload shapes **[verify]** (27 §3.7): the documented `{type, details, resource {project, environment, service,
  deployment}, severity, timestamp}` and the older flat `{type: "DEPLOY", status, deployment, service, project,
  environment, timestamp}` are both read; the status comes from `details.status`, `status` or the type's suffix.
  """
  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ket.Annotations
  alias Ket.Annotations.Annotation
  alias Ket.Error
  alias Ket.Integrations
  alias Ket.Integrations.Integration
  alias Ket.Railway.{Client, Env, Kind, Monitors, Poller}
  alias Ket.Repo
  alias Ket.Scripts.Dispatch

  @hook "railway.deployChanged"
  @failed ~w(FAILED CRASHED)
  @actor %Ket.Actor{kind: :system, id: "railway"}
  # Railway's notification event types for deployments **[verify]** (27 §3.7)
  @event_types ~w(Deployment.queued Deployment.building Deployment.deploying Deployment.deployed
                  Deployment.failed Deployment.crashed Deployment.removed Deployment.slept)
  @type_status %{
    "queued" => "QUEUED",
    "building" => "BUILDING",
    "deploying" => "DEPLOYING",
    "deployed" => "SUCCESS",
    "success" => "SUCCESS",
    "failed" => "FAILED",
    "crashed" => "CRASHED",
    "removed" => "REMOVED",
    "slept" => "SLEEPING",
    "sleeping" => "SLEEPING"
  }
  @words %{
    "SUCCESS" => "succeeded",
    "FAILED" => "failed",
    "CRASHED" => "crashed",
    "BUILDING" => "building",
    "DEPLOYING" => "deploying",
    "QUEUED" => "queued",
    "REMOVED" => "removed",
    "SLEEPING" => "sleeping"
  }

  @doc "The Railway notification event types `register/2` subscribes to."
  @spec event_types() :: [String.t()]
  def event_types, do: @event_types

  # --- the webhook ----------------------------------------------------------------------------------------------------

  @doc """
  A verified delivery to the install's inbound endpoint (`Ket.Railway.Kind.receive/3`): `{:ok, %{"result" =>
  "recorded" | "duplicate" | "ignored"}}` or `{:error, message}` for a body that is not a JSON object.
  """
  @spec receive(map(), binary()) :: {:ok, map()} | {:error, String.t()}
  def receive(inst, body) do
    with {:ok, %{} = json} <- Jason.decode(body),
         %Integration{} = i <- Repo.get(Integration, inst.id) do
      case parse(json) do
        nil -> {:ok, %{"result" => "ignored"}}
        ev -> {:ok, %{"result" => to_string(changed(i, Map.put(ev, :source, "webhook")))}}
      end
    else
      nil -> {:ok, %{"result" => "ignored"}}
      _ -> {:error, "the body is not a JSON object"}
    end
  end

  @doc "A Railway webhook payload as a deploy event, or nil when it is not about a deployment."
  @spec parse(map()) :: map() | nil
  def parse(json) do
    res = obj(json["resource"])
    dep = obj(res["deployment"] || json["deployment"])
    svc = obj(res["service"] || json["service"])
    details = obj(json["details"])
    status = status(first([details["status"], json["status"], dep["status"]]), json["type"])

    with id when is_binary(id) <- first([dep["id"], details["deploymentId"]]),
         sid when is_binary(sid) <- first([svc["id"], details["serviceId"], dep["serviceId"]]),
         true <- is_binary(status) do
      %{
        deployment_id: id,
        service_id: sid,
        service_name: first([svc["name"], details["serviceName"]]),
        status: status,
        previous: nil,
        at: time(json["timestamp"]) || DateTime.utc_now(),
        commit: commit(Map.merge(obj(dep["meta"]), details)),
        url: first([details["url"], dep["staticUrl"]])
      }
    else
      _ -> nil
    end
  end

  defp obj(%{} = m), do: m
  defp obj(_), do: %{}

  defp first(values), do: Enum.find(values, &(&1 != nil))

  defp status(s, _type) when is_binary(s) and s != "", do: String.upcase(s)

  defp status(_s, type) when is_binary(type) do
    type |> String.split(".") |> List.last() |> String.downcase() |> then(&@type_status[&1])
  end

  defp status(_s, _type), do: nil

  # Railway's deployment meta **[verify]**: commitHash, commitMessage, commitAuthor, branch
  defp commit(m),
    do: %{
      sha: m["commitHash"] || m["commitSha"],
      message: m["commitMessage"] && String.slice(m["commitMessage"], 0, 200),
      author: m["commitAuthor"],
      branch: m["branch"]
    }

  defp time(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  defp time(_), do: nil

  # --- the poller's fallback ------------------------------------------------------------------------------------------

  @doc """
  The poller's fallback (`instances` stream): `prev` is what the cursor held for the service, `node` Railway's
  service instance. A deployment or status the cursor did not hold is an event; the first sight of a service is not.
  """
  @spec observed(Integration.t(), map(), map() | nil, map() | nil) :: :ok
  def observed(_i, _svc, nil, _node), do: :ok
  def observed(_i, _svc, _prev, nil), do: :ok

  def observed(i, svc, prev, node) do
    dep = node["latestDeployment"] || %{}
    meta = if is_map(dep["meta"]), do: dep["meta"], else: %{}

    if is_binary(dep["id"]) and is_binary(dep["status"]) and
         {dep["id"], dep["status"]} != {prev["deployment_id"], prev["deployment_status"]} do
      changed(i, %{
        deployment_id: dep["id"],
        service_id: svc.id,
        service_name: node["serviceName"],
        status: dep["status"],
        previous: if(prev["deployment_id"] == dep["id"], do: prev["deployment_status"]),
        service_previous: prev["deployment_status"],
        previous_deployment_id: prev["deployment_id"],
        at: time(dep["createdAt"]) || DateTime.utc_now(),
        commit: commit(meta),
        url: nil,
        source: "poll"
      })
    end

    :ok
  rescue
    e -> Logger.warning("Railway deploy fallback: #{Exception.message(e)}")
  end

  # --- one event ------------------------------------------------------------------------------------------------------

  @doc """
  Records deploy event `ev` of install `i` once: `:recorded`, `:duplicate` (this deployment already had this
  status), `:ignored` (an untracked service or one without a Ket env).
  """
  @spec changed(Integration.t(), map()) :: :recorded | :duplicate | :ignored
  def changed(%Integration{} = i, ev) do
    with true <- ev.service_id in (i.config["services"] || []),
         env_id when is_binary(env_id) <-
           (i.config["service_envs"] || %{})[ev.service_id] || Poller.default_env(i),
         %{} = target <- Monitors.target(env_id) do
      name =
        ev.service_name || get_in(i.cursor || %{}, ["services", ev.service_id, "name"]) ||
          ev.service_id

      record(i, target, Map.put(ev, :service_name, name))
    else
      _ -> :ignored
    end
  end

  defp record(i, target, ev) do
    ref = "railway:" <> ev.deployment_id
    tag = "status:" <> ev.status

    prev =
      Repo.one(
        from a in Annotation,
          where:
            a.project_id == ^target.project_id and a.kind == "deploy" and a.source_ref == ^ref
      )

    if prev && tag in (prev.tags || []) do
      :duplicate
    else
      {:ok, _} = Annotations.upsert_auto(target.project_id, annotation(target, ev, ref, tag))
      previous = ev.previous || previous_status(prev)
      object = object(i, ev, previous)
      events(target.env_id, ev, object)
      hook(i, target.env_id, ev, object)
      :recorded
    end
  end

  defp previous_status(nil), do: nil

  defp previous_status(a),
    do: Enum.find_value(a.tags || [], &tag_status/1)

  defp tag_status("status:" <> s), do: s
  defp tag_status(_tag), do: nil

  defp annotation(target, ev, ref, tag) do
    sha = ev.commit[:sha]
    short = if is_binary(sha), do: " " <> String.slice(sha, 0, 7), else: ""
    word = Map.get(@words, ev.status, String.downcase(ev.status))

    %{
      kind: "deploy",
      source_ref: ref,
      starts_at: ev.at,
      env_id: target.env_id,
      text: String.slice("Deploy #{ev.service_name}#{short} #{word}", 0, 1000),
      tags: ["railway", tag, String.slice("service:" <> ev.service_name, 0, 64)],
      url: ev.url
    }
  end

  defp object(i, ev, previous),
    do: %{
      # the alert subject: a later SUCCESS of the service resolves its railway.deploy_failed incident
      id: ev.service_id,
      integration_id: i.id,
      service_id: ev.service_id,
      service: ev.service_name,
      deployment_id: ev.deployment_id,
      status: ev.status,
      previous_status: previous,
      commit_sha: ev.commit[:sha],
      commit_message: ev.commit[:message],
      branch: ev.commit[:branch],
      url: ev.url,
      at: DateTime.to_iso8601(ev.at),
      source: ev.source
    }

  defp service_view(i, ev) do
    own = Ket.Railway.own?(i.id, ev.service_id)
    rw = if own, do: Env.current() || %{}, else: %{}

    %{
      "id" => ev.service_id,
      "name" => ev.service_name,
      "project" => rw[:project_name],
      "environment" => rw[:environment_name],
      "own" => own
    }
  end

  defp events(env_id, ev, object) do
    types =
      ["railway.deploy_changed"] ++
        cond do
          ev.status in @failed -> ["railway.deploy_failed"]
          ev.status == "SUCCESS" -> ["railway.deploy_succeeded"]
          true -> []
        end

    # Oban's uniqueness is on the dedupe key alone: one key per type
    for type <- types,
        do:
          Ket.Webhooks.enqueue(type, env_id, @actor, object,
            dedupe: "#{type}:#{ev.deployment_id}:#{ev.status}"
          )
  end

  # `RailwayDeployContext` (packages/script-types): the event's object, camelCase, and the #565 flat fields
  defp hook(i, env_id, ev, o) do
    ctx = fn ->
      %{
        "service" => service_view(i, ev),
        "deploymentId" => o.deployment_id,
        "status" => o.status,
        "previous" => ev[:service_previous] || o.previous_status,
        "previousDeploymentId" => ev[:previous_deployment_id],
        "commit" => o.commit_sha,
        "author" => ev.commit[:author],
        "message" => o.commit_message,
        "branch" => o.branch,
        "deployment" => %{
          "id" => o.deployment_id,
          "serviceId" => o.service_id,
          "service" => o.service,
          "status" => o.status,
          "previousStatus" => o.previous_status,
          "commitSha" => o.commit_sha,
          "commitMessage" => o.commit_message,
          "author" => ev.commit[:author],
          "branch" => o.branch,
          "url" => o.url,
          "at" => DateTime.to_unix(ev.at, :millisecond),
          "source" => o.source
        },
        "integrationId" => o.integration_id
      }
    end

    opts = [trigger_id: "railway:#{ev.deployment_id}:#{ev.status}"]

    # off the caller (the inbound webhook request, the poller's instances stream), as Ket.Railway.Hooks fires
    {:ok, _} = Task.start(fn -> dispatch(env_id, ctx, opts) end)
    :ok
  end

  defp dispatch(env_id, ctx, opts) do
    Dispatch.run(env_id, @hook <> ".background", ctx, opts)

    # the sync variant's result is ignored (logged on failure); wait for it within its 30 s maximum
    case Dispatch.run(env_id, @hook, ctx, opts) do
      %Task{} = t -> Task.yield(t, 30_000) || Task.shutdown(t)
      _ -> nil
    end
  rescue
    e -> Logger.warning("railway.deployChanged: #{Exception.message(e)}")
  end

  # --- registration ---------------------------------------------------------------------------------------------------

  @doc """
  Creates the Railway notification rule that sends the project's deployment events to install `i`'s inbound
  endpoint (`Authorization: Bearer <the endpoint's secret>` as a custom header) and keeps its id in the install's
  config (`events_rule_id`). Needs a workspace id (from the token check) and the project. `{:ok, rule}` (`id`,
  `event_types`, `url`) or `{:error, e}`; nothing is stored on failure. The rule it replaces (after an inbound
  secret rotation it still sends the old secret, a 401 each time) is deleted at Railway, best effort. Deleting the
  install leaves the rule at Railway: its deliveries get 401s until it is removed in Railway's project settings.
  """
  @spec register(Integration.t(), map()) :: {:ok, map()} | {:error, Error.t()}
  def register(%Integration{} = i, endpoint) do
    with {:ok, rule} <- create_rule(i, endpoint),
         {:ok, _, _} <-
           Integrations.update(scope(i), i.id, %{config: %{"events_rule_id" => rule.id}}) do
      delete_rule(i, i.config["events_rule_id"], rule.id)
      {:ok, rule}
    end
  end

  @doc """
  Deletes the earlier notification rule `old` once `new` replaces it (`notificationRuleDelete`), best effort: a
  failure is logged and `:ok` is returned either way.
  """
  @spec delete_rule(Integration.t(), String.t() | nil, String.t()) :: :ok
  def delete_rule(%Integration{} = i, old, new)
      when is_binary(old) and old != "" and old != new do
    with {:ok, inst} <- Integrations.resolved(i, nil),
         {:ok, _, _} <- Client.run(Kind.conn(inst), :notification_rule_delete, %{"id" => old}) do
      :ok
    else
      _ -> Logger.warning("railway: the replaced notification rule was not deleted")
    end

    :ok
  end

  def delete_rule(_i, _old, _new), do: :ok

  @doc "The `notificationRuleCreate` call of `register/2`, without storing anything (an Op's `prepare/3`)."
  @spec create_rule(Integration.t(), map()) :: {:ok, map()} | {:error, Error.t()}
  def create_rule(%Integration{} = i, %{url: url, secret: secret}) do
    ws = i.config["workspace_id"]
    pid = i.config["project_id"]

    input = %{
      "workspaceId" => ws,
      "projectId" => pid,
      "eventTypes" => @event_types,
      # **[verify]** the webhook channel config shape (27 §3.7): type, url and up to 20 custom headers
      "channelConfigs" => [
        %{
          "type" => "webhook",
          "url" => url,
          "headers" => %{"Authorization" => "Bearer " <> secret}
        }
      ]
    }

    with :ok <- need(ws, "workspace"),
         :ok <- need(pid, "project"),
         {:ok, inst} <- Integrations.resolved(i, nil),
         {:ok, %{"notificationRuleCreate" => %{"id" => id} = r}, _} <-
           Client.run(Kind.conn(inst), :notification_rule_create, %{"input" => input}) do
      {:ok, %{id: id, event_types: r["eventTypes"] || @event_types, url: url}}
    else
      {:ok, _, _} -> {:error, Error.new(:upstream_error, "Railway did not return the rule")}
      {:error, _} = e -> e
    end
  end

  defp need(v, _what) when is_binary(v) and v != "", do: :ok

  defp need(_v, what),
    do:
      {:error,
       Error.new(
         :invalid_input,
         "the connection does not know its Railway #{what}: connect again with a token that reaches it",
         %{reason: "no_#{what}"}
       )}

  defp scope(i), do: %{org_id: i.org_id, project_id: i.project_id, env_id: i.env_id}

  # --- railway_deployments.list ---------------------------------------------------------------------------------------

  @doc """
  One page of the deployments of install `i`'s tracked services (or of `service_id`), newest first, live from
  Railway: `%{deployments, next}` (`next` is Railway's cursor). `events: true` adds each deployment's steps.
  """
  @spec list(Integration.t(), map()) :: {:ok, map()} | {:error, Error.t()}
  def list(%Integration{} = i, q) do
    tracked = i.config["services"] || []
    sid = q[:service_id]

    vars = %{
      "input" => deployments_input(i, sid),
      "first" => q[:limit] || 20,
      "after" => q[:after]
    }

    with :ok <- tracked?(sid, tracked),
         {:ok, inst} <- Integrations.resolved(i, nil),
         conn = Kind.conn(inst),
         {:ok, %{"deployments" => d}, _} <- Client.run(conn, :deployments, vars) do
      shown = if sid, do: nil, else: tracked
      {:ok, page(d, i, shown, conn, q[:events] == true)}
    end
  end

  # one page of rows; `shown` nil: every service's (a service_id was asked for), else only these services'
  defp page(d, i, shown, conn, events?) do
    names = get_in(i.cursor || %{}, ["services"]) || %{}
    info = d["pageInfo"] || %{}

    rows =
      for %{"node" => n} <- d["edges"] || [],
          shown == nil or n["serviceId"] in shown,
          do: row(n, names, conn, events?)

    %{deployments: rows, next: if(info["hasNextPage"], do: info["endCursor"])}
  end

  defp deployments_input(i, sid) do
    input = %{
      "projectId" => i.config["project_id"],
      "environmentId" => i.config["environment_id"]
    }

    if sid, do: Map.put(input, "serviceId", sid), else: input
  end

  defp tracked?(nil, _tracked), do: :ok

  defp tracked?(sid, tracked) when is_binary(sid),
    do: if(sid in tracked, do: :ok, else: untracked(sid))

  defp untracked(sid), do: {:error, Error.new(:not_found, "service #{sid} is not tracked")}

  defp row(n, names, conn, events?) do
    c = commit(obj(n["meta"]))

    %{
      id: n["id"],
      service_id: n["serviceId"],
      service: get_in(names, [n["serviceId"], "name"]),
      status: n["status"],
      created_at: n["createdAt"],
      status_updated_at: n["statusUpdatedAt"],
      url: n["staticUrl"],
      can_rollback: n["canRollback"] == true,
      commit_sha: c.sha,
      commit_message: c.message,
      author: c.author,
      branch: c.branch,
      instances:
        for(
          r <- n["instances"] || [],
          do: %{id: r["id"], region: r["region"], status: r["status"]}
        ),
      events: if(events?, do: steps(conn, n["id"]))
    }
  end

  defp steps(conn, id) do
    case Client.run(conn, :deployment_events, %{"id" => id}) do
      {:ok, %{"deploymentEvents" => e}, _} ->
        for %{"node" => n} <- e["edges"] || [],
            do: %{step: n["step"], created_at: n["createdAt"], completed_at: n["completedAt"]}

      _ ->
        nil
    end
  end
end
