defmodule Ket.Railway.Poller do
  @moduledoc """
  The Railway metrics poller (27 §7, #564), queue `integrations`. A cron job each minute (`cron/0`) queues one
  unique job per enabled `railway` install and deletes retired monitors past `railway.retired_keep`; the install's
  job runs its due streams in priority order within the token's budget, then a little backfill.

  | Stream | Query | Every | Priority |
  |---|---|---|---|
  | `instances` | `KetInstances` per tracked environment: service and replica monitors, states (`Ket.Railway.Monitors`) | 60 s | 1 |
  | `ket_metrics` | `KetMetrics` of Ket's own service, per replica | 60 s | 2 |
  | `service_metrics` | `KetMetrics` per environment without `serviceId`, else per service | 60 s | 3 |
  | `volumes` | `KetVolumes`, then `KetVolumeMetrics` per volume | 300 s | 4 |
  | `http` | `KetHttpMetrics` per tracked service with a public domain | 300 s | 5 |
  | `usage` | `KetUsage` per Railway project: usage and cost (`Ket.Railway.Usage`, #573) | 3600 s | 6 |
  | `edge` | `KetHttpLogs` (and `KetTrace` for edge spans) per the install's `edge_sync` mode (`Ket.Railway.Edge`) | 60 s | 7 |
  | `logs` | `KetDeploymentLogs` / `KetBuildLogs` per service with the import on (`Ket.Railway.Logs`, #573) | 60 s | 8 |

  The `edge` stream also writes the edge-only 5xx it stored per service as `railway.http.errors_edge_only` (a
  counter on the service monitor).

  - **Deploy events** (#573): the `instances` stream compares each service's latest deployment and status with
    the cursor and hands a change to `Ket.Railway.Deploys.observed/4`, the fallback of the project webhook.

  - **Windows**: a metrics query reads from its watermark minus 5 minutes (at most 6 hours back; the backfill
    covers more) to now at the service's `sample_s` (default 30); revised points replace through `krm_samples`'
    replace key. Watermarks live in the install's `cursor`.
  - **Per replica**: grouped by `DEPLOYMENT_INSTANCE_ID`; an answer without replica tags falls back to
    `DEPLOYMENT_ID` grouping, marks the service `per_replica: false` and is tried again after 6 hours. The
    environment-wide query falls back to one query per service when refused or untagged.
  - **Writes**: `Ket.Railway.Mapping` series go through `Ket.Krm.Ingest.samples/3` and the `krm` WAL kind
    (`opts[:sink]`, default `Ket.Krm.Ingest.append/2`) as if a monitor had sent them; points older than 10 minutes
    re-roll their range (the late-data path, `Ket.Krm.Ingest.late/3`). Replica series of a replica without a
    monitor land on the service monitor with their replica labels. Counters by accumulation (network, HTTP
    requests) keep a running total per series in the cursor.
  - **Budget** (`Ket.Railway.Budget.plan/3`): streams stretch from the lowest priority up when the projected calls
    pass the install's `budget_share` of the token's hourly limit; a 429 or the share running out stops the run.
  - **Backfill** (27 §7.4): `backfill/3` marks services to fill `days` (≤ 30) back; each run reads up to 4 chunks
    of 6 hours at `sampleRateSeconds` 300 after the live streams, resumable from the cursor.
  """
  use Oban.Worker,
    queue: :integrations,
    max_attempts: 1,
    unique: [period: 55, fields: [:worker, :args], states: [:available, :scheduled, :executing]]

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ket.Error
  alias Ket.Integrations
  alias Ket.Integrations.Integration
  alias Ket.Krm.{Ingest, Monitor}
  alias Ket.Otel.Import
  alias Ket.Railway.{Budget, Client, Deploys, Edge, Env, Kind, Logs, Mapping, Monitors, Usage}
  alias Ket.Repo

  @streams [
    %{name: "instances", priority: 1, every_s: 60},
    %{name: "ket_metrics", priority: 2, every_s: 60},
    %{name: "service_metrics", priority: 3, every_s: 60},
    %{name: "volumes", priority: 4, every_s: 300},
    %{name: "http", priority: 5, every_s: 300},
    %{name: "usage", priority: 6, every_s: 3600},
    %{name: "edge", priority: 7, every_s: 60},
    %{name: "logs", priority: 8, every_s: 60}
  ]
  @overlap_ms 5 * 60_000
  @first_ms 10 * 60_000
  @max_back_ms 6 * 3_600_000
  @chunk_ms 6 * 3_600_000
  @backfill_rate 300
  @chunks_per_run 4
  @slack_ms 5_000
  @retry_replica_ms 6 * 3_600_000
  @acc_keep_ms 2 * 86_400_000
  @default_sample_s 30
  @max_instance_pages 10
  @default_keep_days 30
  @per_replica [:DEPLOYMENT_INSTANCE_ID, :REGION, :DEPLOYMENT_ID]
  @per_deployment [:DEPLOYMENT_ID, :REGION]

  @doc "The `Oban.Cron` entry: every minute."
  def cron, do: {"* * * * *", __MODULE__}

  @doc "The streams (name, priority, default interval)."
  def streams, do: @streams

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"install" => id}}) do
    case poll(id, System.system_time(:millisecond)) do
      {:ok, _} -> :ok
      {:error, %Error{} = e} -> {:error, e.message}
    end
  end

  def perform(%Oban.Job{}), do: dispatch(DateTime.utc_now())

  @doc "The cron's work: one poll job per enabled `railway` install, and retired monitors past their keep deleted."
  @spec dispatch(DateTime.t()) :: :ok
  def dispatch(now) do
    for id <- installs(), do: enqueue(id)

    keep =
      case Ket.Railway.setting("railway.retired_keep", @default_keep_days) do
        n when is_integer(n) and n > 0 -> n
        _ -> @default_keep_days
      end

    Monitors.delete_retired(now, keep)
    :ok
  end

  defp installs,
    do:
      Repo.all(
        from i in Integration,
          where: i.kind == "railway" and i.enabled and is_nil(i.deleted_at),
          select: i.id
      )

  @doc "Queues a poll of install `id` now (connect and track start it at once). Never fails the caller."
  @spec enqueue(String.t()) :: :ok
  def enqueue(id) do
    %{"install" => id} |> new() |> Oban.insert()
    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  # --- the poll -----------------------------------------------------------------------------------------------------

  @doc """
  Runs install `id`'s due streams and backfill at `now` (ms) and saves its cursor. `opts`: `sink` (`fn env_id,
  entries -> :ok | {:error, e}`), `nodes` (Ket's replicas for self-monitor adoption, default `Monitors.cluster_nodes/0`:
  every node of the cluster), `log_sink` (`fn install, env_id, request, token -> {:ok, stats} | {:error, m}`,
  default `Ket.Otel.Import.write/6` with `source: "railway"`), `force` (run every stream), `conn` (the analytics connection the edge stream reads
  with). `{:ok, %{ran: [stream], errors: %{stream => message}, stopped}}`.
  """
  @spec poll(String.t(), integer(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def poll(id, now, opts \\ []) do
    with %Integration{kind: "railway", enabled: true, deleted_at: nil} = i <-
           Repo.get(Integration, id),
         {:ok, inst} <- Integrations.resolved(i, nil) do
      ctx = context(i, inst, now, opts)
      start = i.cursor || %{}
      {cursor, report} = run_streams(ctx, start)

      cursor =
        if report.stopped, do: cursor, else: run_backfill(ctx, cursor)

      cursor = prune(cursor, now)
      update_cursor(i, &merge_backfill(&1, start, cursor))
      {:ok, report}
    else
      {:error, %Error{}} = e -> e
      _ -> {:error, Error.new(:not_found, "no enabled railway install #{id}")}
    end
  end

  @doc false
  def context(i, inst, now, opts) do
    cfg = inst.config
    own = own_service(i)
    settings = cfg["service_settings"] || %{}

    services =
      for sid <- Enum.uniq(cfg["services"] || []),
          is_binary(sid),
          do: service_ctx(i, cfg, sid, sid == own, settings[sid])

    %{
      install: i,
      conn: Kind.conn(inst),
      copts: [class: :background, share: cfg["budget_share"] || 0.5],
      services: services,
      now: now,
      sink: Keyword.get(opts, :sink, &Ingest.append/2),
      nodes: Keyword.get_lazy(opts, :nodes, &Monitors.cluster_nodes/0),
      log_sink: Keyword.get(opts, :log_sink, &import_logs/4),
      force: Keyword.get(opts, :force, false),
      read: Keyword.take(opts, [:conn]),
      targets: %{}
    }
  end

  defp import_logs(i, env_id, request, token),
    do: Import.write(%{id: i.id, kind: i.kind}, env_id, "logs", request, token, source: "railway")

  defp service_ctx(i, cfg, sid, own, s) do
    s = if is_map(s), do: s, else: %{}

    %{
      id: sid,
      own: own,
      env_id: (cfg["service_envs"] || %{})[sid] || default_env(i),
      project_id: s["project_id"] || cfg["project_id"],
      environment_id: s["environment_id"] || cfg["environment_id"],
      sample_s: sample_s(s["sample_s"]),
      http_metrics: s["http_metrics"] != false,
      volumes: s["volumes"] != false,
      measurements: s["measurements"],
      logs: s["logs"] == true,
      build_logs: s["build_logs"] == true
    }
  end

  defp sample_s(n) when is_integer(n) and n >= 10 and n <= 300, do: n
  defp sample_s(_), do: @default_sample_s

  # Ket's own service when `i` is the instance connection
  @doc false
  def own_service(i) do
    case Env.current() do
      %{service_id: sid} -> if Ket.Railway.setting("railway.connection_id") == i.id, do: sid
      _ -> nil
    end
  end

  @doc "The env a service maps to when none is set: the install's env, else the first production env of the org."
  @spec default_env(Integration.t()) :: String.t() | nil
  def default_env(%Integration{env_id: env}) when is_binary(env), do: env

  def default_env(%Integration{} = i) do
    envs =
      for p <- projects(i), e <- Ket.Tenancy.list_environments(p.id), do: e

    case Enum.find(envs, &(&1.kind == :production)) || List.first(envs) do
      nil -> nil
      e -> e.id
    end
  end

  defp projects(%Integration{project_id: p}) when is_binary(p),
    do: [Ket.Tenancy.get_project(p)] |> Enum.reject(&is_nil/1)

  defp projects(i),
    do: i.org_id |> Ket.Tenancy.list_projects() |> Enum.sort_by(& &1.inserted_at, DateTime)

  # --- streams ------------------------------------------------------------------------------------------------------

  @doc """
  The streams of an install's context with their calls per run (`calls`) and the stretch the budget gives them
  for the token's hourly `limit` (`Ket.Railway.Budget.plan/3`): `{[%{name, priority, every_s, calls, stretch}],
  throttled?}`.
  """
  @spec plan(map(), map(), non_neg_integer() | nil) :: {[map()], boolean()}
  def plan(ctx, cursor, limit) do
    specs =
      for s <- @streams, n = calls(s.name, ctx, cursor), n > 0, do: Map.put(s, :calls, n)

    share = Keyword.get(ctx.copts, :share, 0.5)

    {planned, throttled} =
      Budget.plan(Enum.map(specs, &%{&1 | every_s: &1.every_s / &1.calls}), limit, share)

    stretch = Map.new(planned, &{&1.name, &1.stretch})
    {Enum.map(specs, &Map.put(&1, :stretch, stretch[&1.name])), throttled}
  end

  defp calls("instances", ctx, _cursor), do: ctx.services |> envs() |> length()

  defp calls("ket_metrics", ctx, _cursor),
    do: if(Enum.any?(ctx.services, & &1.own), do: 1, else: 0)

  defp calls("service_metrics", ctx, _cursor),
    do: ctx.services |> Enum.reject(& &1.own) |> envs() |> length()

  defp calls("volumes", ctx, cursor) do
    with_volumes = Enum.filter(ctx.services, & &1.volumes)
    known = map_size(cursor["volumes"] || %{})
    if with_volumes == [], do: 0, else: length(envs(with_volumes)) + known
  end

  defp calls("http", ctx, cursor),
    do: Enum.count(ctx.services, &(&1.http_metrics and public?(cursor, &1.id)))

  defp calls("edge", ctx, cursor), do: Edge.calls(ctx, cursor)
  defp calls("usage", ctx, _cursor), do: Usage.calls(ctx)
  defp calls("logs", ctx, _cursor), do: Logs.calls(ctx)

  # a service's public domain is known after the first instances run; until then it is counted
  defp public?(cursor, sid), do: get_in(cursor, ["services", sid, "public"]) != false

  defp envs(services),
    do: services |> Enum.map(&{&1.project_id, &1.environment_id}) |> Enum.uniq()

  defp run_streams(ctx, cursor) do
    rate = Budget.state(Budget.key(ctx.conn.token))
    {specs, throttled} = plan(ctx, cursor, rate.limit)
    cursor = Map.put(cursor, "throttled", throttled)
    report = %{ran: [], errors: %{}, stopped: false}

    Enum.reduce_while(specs, {cursor, report}, fn s, {cur, rep} ->
      if due?(ctx, cur, s), do: run_stream(ctx, s, cur, rep), else: {:cont, {cur, rep}}
    end)
  end

  defp run_stream(ctx, s, cur, rep) do
    case safe(fn -> stream(s.name, ctx, cur) end) do
      {:ok, cur} ->
        {:cont, {mark(cur, s.name, ctx.now, nil), %{rep | ran: rep.ran ++ [s.name]}}}

      {:error, %Error{code: :rate_limited} = e} ->
        {:halt,
         {mark(cur, s.name, nil, e.message),
          %{rep | errors: Map.put(rep.errors, s.name, e.message), stopped: true}}}

      {:error, e} ->
        msg = message(e)

        {:cont,
         {mark(cur, s.name, ctx.now, msg), %{rep | errors: Map.put(rep.errors, s.name, msg)}}}
    end
  end

  defp due?(%{force: true}, _cursor, _s), do: true

  defp due?(ctx, cursor, s) do
    case get_in(cursor, ["streams", s.name, "at"]) do
      at when is_integer(at) -> ctx.now - at >= s.every_s * s.stretch * 1000 - @slack_ms
      _ -> true
    end
  end

  defp mark(cursor, name, at, error) do
    prev = get_in(cursor, ["streams", name]) || %{}

    entry =
      Map.merge(prev, %{"error" => error}) |> then(&if(at, do: Map.put(&1, "at", at), else: &1))

    put_in(cursor, [Access.key("streams", %{}), name], entry)
  end

  defp safe(fun) do
    fun.()
  rescue
    e ->
      Logger.warning("Railway poller: #{Exception.message(e)}")
      {:error, Error.new(:internal, "the stream failed")}
  end

  defp message(%Error{message: m}), do: m
  defp message(other), do: inspect(other)

  # --- instances ----------------------------------------------------------------------------------------------------

  defp stream("instances", ctx, cursor) do
    ctx.services
    |> Enum.group_by(&{&1.project_id, &1.environment_id})
    |> Enum.reduce_while({:ok, cursor}, fn {{pid, eid}, svcs}, {:ok, cur} ->
      case env_instances(ctx, eid, nil, [], @max_instance_pages) do
        {:ok, env, nodes} ->
          cur = put_name(cur, "environments", eid, env["name"])
          cur = project_name(ctx, cur, pid)
          {:cont, {:ok, Enum.reduce(svcs, cur, &instances(ctx, &2, &1, nodes))}}

        {:error, _} = e ->
          {:halt, e}
      end
    end)
  end

  defp stream("ket_metrics", ctx, cursor),
    do: metrics_each(ctx, cursor, Enum.filter(ctx.services, & &1.own))

  defp stream("service_metrics", ctx, cursor) do
    ctx.services
    |> Enum.reject(& &1.own)
    |> Enum.group_by(&{&1.project_id, &1.environment_id})
    |> Enum.reduce_while({:ok, cursor}, fn {{pid, eid}, svcs}, {:ok, cur} ->
      case env_metrics(ctx, cur, pid, eid, svcs) do
        {:ok, cur} -> {:cont, {:ok, cur}}
        {:error, %Error{code: :rate_limited}} = e -> {:halt, e}
        # refused or untagged: one query per service (27 §7.1)
        {:error, _} -> step(metrics_each(ctx, cur, svcs))
      end
    end)
  end

  defp stream("volumes", ctx, cursor) do
    ctx.services
    |> Enum.filter(& &1.volumes)
    |> Enum.group_by(&{&1.project_id, &1.environment_id})
    |> Enum.reduce_while({:ok, cursor}, fn {{_pid, eid}, svcs}, {:ok, cur} ->
      env_volumes(ctx, cur, eid, svcs)
    end)
  end

  defp stream("http", ctx, cursor) do
    ctx.services
    |> Enum.filter(&(&1.http_metrics and public?(cursor, &1.id)))
    |> Enum.reduce_while({:ok, cursor}, fn svc, {:ok, cur} -> step(http(ctx, cur, svc)) end)
  end

  defp stream("edge", ctx, cursor) do
    with {:ok, cursor, counts} <- Edge.sync(ctx, cursor) do
      series =
        for {svc, n} <- counts,
            s <- Mapping.edge_only(service_info(cursor, svc, nil), ctx.now, n),
            do: s

      write(ctx, cursor, series, :live)
    end
  end

  defp stream("usage", ctx, cursor), do: Usage.stream(ctx, cursor, &write(ctx, &1, &2, :live))
  defp stream("logs", ctx, cursor), do: Logs.stream(ctx, cursor)

  @doc false
  # every service instance of environment `eid`, 100 per page, at most `pages` pages
  def env_instances(ctx, eid, page_cursor, acc, pages) do
    case Client.run(
           ctx.conn,
           :instances,
           %{"environmentId" => eid, "after" => page_cursor},
           ctx.copts
         ) do
      {:ok, data, _} ->
        env = data["environment"] || %{}
        conn = env["serviceInstances"] || %{}
        acc = acc ++ for(%{"node" => n} <- conn["edges"] || [], do: n)

        case next_page(conn["pageInfo"], pages) do
          nil -> {:ok, env, acc}
          c -> env_instances(ctx, eid, c, acc, pages - 1)
        end

      {:error, _} = e ->
        e
    end
  end

  defp next_page(%{"hasNextPage" => true, "endCursor" => c}, pages)
       when is_binary(c) and pages > 1,
       do: c

  defp next_page(_info, _pages), do: nil

  defp env_volumes(ctx, cur, eid, svcs) do
    case Client.run(ctx.conn, :volumes, %{"environmentId" => eid}, ctx.copts) do
      {:ok, data, _} ->
        vis =
          for %{"node" => n} <- get_in(data, ["environment", "volumeInstances", "edges"]) || [],
              do: n

        step(volumes(ctx, cur, svcs, vis))

      {:error, _} = e ->
        {:halt, e}
    end
  end

  defp step({:ok, cur}), do: {:cont, {:ok, cur}}
  defp step({:error, _} = e), do: {:halt, e}

  defp project_name(ctx, cursor, pid) do
    rw = Env.current() || %{}

    cond do
      pid == nil or get_in(cursor, ["names", "projects", pid]) ->
        cursor

      rw[:project_id] == pid and rw[:project_name] ->
        put_name(cursor, "projects", pid, rw[:project_name])

      true ->
        case Client.run(ctx.conn, :project, %{"id" => pid}, ctx.copts) do
          {:ok, %{"project" => %{"name" => name}}, _} -> put_name(cursor, "projects", pid, name)
          _ -> cursor
        end
    end
  end

  defp put_name(cursor, _what, _id, nil), do: cursor

  defp put_name(cursor, what, id, name),
    do: put_in(cursor, [Access.key("names", %{}), Access.key(what, %{}), id], name)

  # one tracked service against the environment's service instances
  defp instances(ctx, cursor, svc, nodes) do
    node = Enum.find(nodes, &(&1["serviceId"] == svc.id))
    dep = get_in(node || %{}, ["latestDeployment"]) || %{}

    info =
      cursor
      |> service_info(svc, node)
      |> Map.merge(%{own: svc.own, deployment_id: dep["id"], deployment_status: dep["status"]})

    # the one firing path of railway.deployChanged (with the webhook): Deploys dedupes per deployment and status
    Deploys.observed(ctx.install, svc, get_in(cursor, ["services", svc.id]), node)

    with %{} = target <- target(ctx, svc),
         {:ok, sm} <- Monitors.service_monitor(target, info),
         do: sync_service(ctx, target, svc, info, sm, node)

    entry = %{
      "name" => info[:name],
      "region" => info[:region],
      "public" => public_domain?(node),
      "deployment_id" => dep["id"],
      "deployment_status" => dep["status"],
      "replicas" => length(dep["instances"] || []),
      "present" => node != nil
    }

    put_in(cursor, [Access.key("services", %{}), svc.id], entry)
  end

  defp sync_service(_ctx, _target, _svc, _info, sm, nil),
    do: Monitors.service_state(sm, [], "railway: not in the environment")

  defp sync_service(ctx, target, svc, info, sm, node) do
    dep = node["latestDeployment"] || %{}
    replicas = Monitors.sync_replicas(target, info, dep["instances"] || [], dep["id"], ctx.now)

    replicas =
      if svc.own, do: Monitors.adopt(target, info, ctx.nodes, replicas), else: replicas

    Monitors.service_state(sm, Map.values(replicas))
  end

  defp public_domain?(nil), do: false

  defp public_domain?(node) do
    d = node["domains"] || %{}
    (d["serviceDomains"] || []) != [] or (d["customDomains"] || []) != []
  end

  # what Mapping and Monitors know of a service: names from the cursor and Railway, the service's region
  defp service_info(cursor, svc, node) do
    known = get_in(cursor, ["services", svc.id]) || %{}

    %{
      id: svc.id,
      name: (node && node["serviceName"]) || known["name"],
      region: (node && node["region"]) || known["region"],
      project_id: svc.project_id,
      environment_id: svc.environment_id,
      project: get_in(cursor, ["names", "projects", svc.project_id]),
      environment: get_in(cursor, ["names", "environments", svc.environment_id]),
      measurements: svc.measurements
    }
  end

  defp target(_ctx, %{env_id: nil}), do: nil
  defp target(_ctx, svc), do: Monitors.target(svc.env_id)

  # --- metrics ------------------------------------------------------------------------------------------------------

  defp metrics_each(ctx, cursor, svcs) do
    Enum.reduce_while(svcs, {:ok, cursor}, fn svc, {:ok, cur} ->
      step(service_metrics(ctx, cur, svc))
    end)
  end

  defp service_metrics(ctx, cursor, svc) do
    key = "metrics:" <> svc.id
    {from, to} = window(ctx, cursor, key)
    vars = vars(svc, from, to, svc.sample_s) |> Map.put("serviceId", svc.id)

    with {:ok, results, cursor} <- grouped(ctx, cursor, [svc], vars) do
      series = Mapping.metrics(results, %{svc.id => service_info(cursor, svc, nil)}, svc.id)

      with {:ok, cursor} <- write(ctx, cursor, series, :live),
           do: {:ok, watermark(cursor, key, to)}
    end
  end

  defp env_metrics(ctx, cursor, pid, eid, svcs) do
    key = "metrics_env:" <> to_string(eid)
    {from, to} = window(ctx, cursor, key)
    vars = vars(hd(svcs), from, to, svcs |> Enum.map(& &1.sample_s) |> Enum.min())
    vars = %{vars | "projectId" => pid, "environmentId" => eid}

    with {:ok, results, cursor} <- grouped(ctx, cursor, svcs, vars, [:SERVICE_ID]),
         :ok <- tagged(results) do
      infos = Map.new(svcs, &{&1.id, service_info(cursor, &1, nil)})

      with {:ok, cursor} <- write(ctx, cursor, Mapping.metrics(results, infos), :live),
           do: {:ok, watermark(cursor, key, to)}
    end
  end

  defp tagged([]), do: :ok

  defp tagged(results) do
    if Enum.any?(results, &is_binary(get_in(&1, ["tags", "serviceId"]))),
      do: :ok,
      else:
        {:error, Error.new(:upstream_error, "the environment-wide answer has no service tags")}
  end

  # per replica unless the service fell back to deployments (retried after 6 h); an untagged answer falls back
  defp grouped(ctx, cursor, svcs, vars, extra \\ []) do
    per = Enum.all?(svcs, &per_replica?(ctx, cursor, &1.id))
    by = extra ++ if(per, do: @per_replica, else: @per_deployment)

    with {:ok, results} <- query(ctx, :metrics, Map.put(vars, "groupBy", by)),
         do: regroup(ctx, cursor, svcs, vars, extra, per, results)
  end

  defp regroup(ctx, cursor, svcs, vars, extra, per, results) do
    cond do
      per and results != [] and not Mapping.per_replica?(results) ->
        cursor = Enum.reduce(svcs, cursor, &set_per_replica(&2, &1.id, false, ctx.now))
        q = query(ctx, :metrics, Map.put(vars, "groupBy", extra ++ @per_deployment))
        with {:ok, results} <- q, do: {:ok, results, cursor}

      per ->
        {:ok, results, Enum.reduce(svcs, cursor, &set_per_replica(&2, &1.id, true, ctx.now))}

      true ->
        {:ok, results, cursor}
    end
  end

  defp per_replica?(ctx, cursor, sid) do
    case get_in(cursor, ["per_replica", sid]) do
      %{"ok" => false, "at" => at} -> ctx.now - at >= @retry_replica_ms
      _ -> true
    end
  end

  defp set_per_replica(cursor, sid, ok, now) do
    case get_in(cursor, ["per_replica", sid]) do
      %{"ok" => ^ok} when ok -> cursor
      _ -> put_in(cursor, [Access.key("per_replica", %{}), sid], %{"ok" => ok, "at" => now})
    end
  end

  defp query(ctx, op, vars) do
    case Client.run(ctx.conn, op, vars, ctx.copts) do
      {:ok, data, _} -> {:ok, data["metrics"] || []}
      {:error, _} = e -> e
    end
  end

  defp vars(svc, from, to, sample_s),
    do: %{
      "projectId" => svc.project_id,
      "environmentId" => svc.environment_id,
      "startDate" => iso(from),
      "endDate" => iso(to),
      "sampleRateSeconds" => sample_s
    }

  defp window(ctx, cursor, key) do
    wm = get_in(cursor, ["wm", key])
    from = if is_integer(wm), do: wm - @overlap_ms, else: ctx.now - @first_ms
    {max(from, ctx.now - @max_back_ms), ctx.now}
  end

  defp watermark(cursor, key, to), do: put_in(cursor, [Access.key("wm", %{}), key], to)

  # --- volumes and HTTP ---------------------------------------------------------------------------------------------

  defp volumes(ctx, cursor, svcs, vis) do
    by_sid = Map.new(svcs, &{&1.id, &1})

    vis
    |> Enum.filter(&Map.has_key?(by_sid, &1["serviceId"]))
    |> Enum.reduce_while({:ok, Map.put_new(cursor, "volumes", %{})}, fn vi, {:ok, cur} ->
      svc = by_sid[vi["serviceId"]]
      key = "volume:" <> to_string(vi["volumeId"])
      {from, to} = window(ctx, cur, key)
      cur = put_in(cur, ["volumes", to_string(vi["volumeId"])], get_in(vi, ["volume", "name"]))

      vars =
        svc
        |> vars(from, to, max(svc.sample_s, 60))
        |> Map.put("volumeId", vi["volumeId"])

      with {:ok, results} <- query(ctx, :volume_metrics, vars),
           series = Mapping.volume(results, vi, service_info(cur, svc, nil), ctx.now),
           {:ok, cur} <- write(ctx, cur, series, :live) do
        {:cont, {:ok, watermark(cur, key, to)}}
      else
        {:error, _} = e -> {:halt, e}
      end
    end)
  end

  defp http(ctx, cursor, svc) do
    key = "http:" <> svc.id
    {from, to} = window(ctx, cursor, key)

    vars = %{
      "serviceId" => svc.id,
      "environmentId" => svc.environment_id,
      "startDate" => iso(from),
      "endDate" => iso(to),
      "stepSeconds" => 60
    }

    with {:ok, data, _} <- Client.run(ctx.conn, :http_metrics, vars, ctx.copts),
         {:ok, cursor} <-
           write(ctx, cursor, Mapping.http(data, service_info(cursor, svc, nil)), :live) do
      {:ok, watermark(cursor, key, to)}
    end
  end

  # --- backfill -----------------------------------------------------------------------------------------------------

  @doc """
  Marks `service_ids` of install `i` for a backfill of `days` (1..30) ending at `now` (ms); the poller reads it in
  6-hour chunks after its live streams. Returns `{:ok, install}`.
  """
  @spec backfill(Integration.t(), [String.t()], pos_integer(), integer()) ::
          {:ok, Integration.t()}
  def backfill(%Integration{} = i, service_ids, days, now) do
    days = days |> max(1) |> min(30)

    entries =
      Map.new(service_ids, fn sid ->
        {sid,
         %{
           "from" => now - days * 86_400_000,
           "next" => now - days * 86_400_000,
           "to" => now,
           "days" => days
         }}
      end)

    update_cursor(i, &Map.update(&1, "backfill", entries, fn b -> Map.merge(b, entries) end))
  end

  @doc "Drops the backfill of `service_ids` (untracked services)."
  @spec cancel_backfill(Integration.t(), [String.t()]) :: {:ok, Integration.t()}
  def cancel_backfill(%Integration{} = i, service_ids) do
    update_cursor(i, &Map.update(&1, "backfill", %{}, fn b -> Map.drop(b, service_ids) end))
  end

  defp run_backfill(ctx, cursor) do
    pending =
      for {sid, %{"next" => n, "to" => t}} <- cursor["backfill"] || %{},
          n < t,
          svc = Enum.find(ctx.services, &(&1.id == sid)),
          do: svc

    # Stream.cycle/1 raises on an empty list
    chunks =
      if pending == [], do: [], else: pending |> Stream.cycle() |> Enum.take(@chunks_per_run)

    Enum.reduce_while(chunks, cursor, fn svc, cur ->
      case backfill_chunk(ctx, cur, svc) do
        {:ok, cur} -> {:cont, cur}
        {:error, _} -> {:halt, cur}
      end
    end)
  end

  @doc false
  # one 6-hour chunk of `svc`'s backfill, written through the late-data path
  def backfill_chunk(ctx, cursor, svc) do
    case get_in(cursor, ["backfill", svc.id]) do
      %{"next" => from, "to" => to} when from < to ->
        upto = min(from + @chunk_ms, to)
        # chunks do not overlap: the end is exclusive
        vars = vars(svc, from, upto - 1, @backfill_rate) |> Map.put("serviceId", svc.id)

        with {:ok, results, cursor} <- grouped(ctx, cursor, [svc], vars),
             series =
               Mapping.metrics(results, %{svc.id => service_info(cursor, svc, nil)}, svc.id),
             {:ok, cursor} <- write(ctx, cursor, series, {:backfill, svc.id}) do
          {:ok, update_in(cursor, ["backfill", svc.id], &Map.put(&1, "next", upto))}
        end

      _ ->
        {:ok, cursor}
    end
  end

  # --- writes -------------------------------------------------------------------------------------------------------

  @doc false
  # `railway_usage.get {refresh: true}` writes its series like the stream
  def write_series(ctx, cursor, series), do: write(ctx, cursor, series, :live)

  # series → monitors → `Ket.Krm.Ingest.samples/3` → the sink; the late path re-rolls old points
  defp write(_ctx, cursor, [], _mode), do: {:ok, cursor}

  defp write(ctx, cursor, series, mode) do
    by_monitor =
      series
      |> Enum.group_by(&{&1.service_id, &1.monitor})
      |> Enum.flat_map(fn {{sid, mon}, list} ->
        case resolve(ctx, cursor, sid, mon) do
          nil -> []
          m -> [{m, list}]
        end
      end)
      |> Enum.group_by(fn {m, _} -> m.id end)
      |> Enum.map(fn {_id, pairs} -> {elem(hd(pairs), 0), Enum.flat_map(pairs, &elem(&1, 1))} end)

    Enum.reduce_while(by_monitor, {:ok, cursor}, fn
      {m, list}, {:ok, cur} ->
        {items, cur} = items(m, list, cur, mode)
        {entries, stats} = Ingest.samples(m, items, ctx.now)

        case ctx.sink.(m.env_id, entries) do
          :ok ->
            Ingest.late(m, stats, ctx.now)
            {:cont, {:ok, cur}}

          {:error, _} = e ->
            {:halt, e}
        end
    end)
  end

  # a replica series without its replica monitor goes to the service monitor, labels kept
  defp resolve(ctx, cursor, sid, monitor) do
    svc = Enum.find(ctx.services, &(&1.id == sid))

    with %{} = svc <- svc,
         %{} = target <- target(ctx, svc) do
      replica =
        case monitor do
          {:replica, iid} -> replica_monitor(target.env_id, svc.id, iid)
          _ -> nil
        end

      # a disabled monitor's data is refused, as from its agent
      case replica || service_monitor(target, cursor, svc) do
        %Monitor{enabled: false} -> nil
        m -> m
      end
    else
      _ -> nil
    end
  end

  defp replica_monitor(env_id, sid, iid) do
    Enum.find(Monitors.group(env_id, sid), &(&1.platform_ref["replica_id"] == iid))
  end

  defp service_monitor(target, cursor, svc) do
    case Monitors.service_monitor(target, service_info(cursor, svc, nil)) do
      {:ok, m} -> m
      _ -> nil
    end
  end

  defp items(%Monitor{} = m, list, cursor, mode) do
    hashes =
      list
      |> Enum.map(&{&1.name, Enum.to_list(Map.put(&1.labels, "monitor", m.name))})
      |> Ket.Wire.krm_series_hashes()

    list
    |> Enum.zip(hashes)
    |> Enum.map_reduce(cursor, fn {s, hash}, cur ->
      d = %{name: s.name, kind: s.kind, unit: s.unit, labels: s.labels, hash: hash}

      {points, cur} =
        if s.acc, do: accumulate(cur, "#{m.id}|#{hash}", s.points, mode), else: {s.points, cur}

      {for({ts, v} <- points, do: {d, {ts, v, nil, nil, nil, nil}}), cur}
    end)
    |> then(fn {lists, cur} -> {Enum.concat(lists), cur} end)
  end

  # shortcut: per-sample increments become a running total kept in the cursor; live totals start at 0 at first
  # sight and revised overlap points are not re-added. A backfill totals from 0 at its start and stops before the
  # live series' first point, so the junction reads as a counter reset. Upgrade once Railway's network values are
  # verified cumulative (27 §7.2 [verify]): then they are stored as sent.
  defp accumulate(cursor, key, points, :live) do
    {first, last, total} =
      case get_in(cursor, ["acc", key]) do
        [f, l, t] -> {f, l, t}
        _ -> {nil, nil, 0.0}
      end

    {out, {last, total}} =
      Enum.flat_map_reduce(points, {last, total}, fn {ts, v}, {l, t} ->
        if is_integer(l) and ts <= l, do: {[], {l, t}}, else: {[{ts, t + v}], {ts, t + v}}
      end)

    first = first || (List.first(out) && elem(List.first(out), 0))

    cursor =
      if last,
        do: put_in(cursor, [Access.key("acc", %{}), key], [first, last, total]),
        else: cursor

    {out, cursor}
  end

  defp accumulate(cursor, key, points, {:backfill, sid}) do
    live_first =
      case get_in(cursor, ["acc", key]) do
        [f, _, _] when is_integer(f) -> f
        _ -> nil
      end

    total = get_in(cursor, ["backfill", sid, "acc", key]) || 0.0

    {out, total} =
      points
      |> Enum.reject(fn {ts, _} -> is_integer(live_first) and ts >= live_first end)
      |> Enum.map_reduce(total, fn {ts, v}, t -> {{ts, t + v}, t + v} end)

    {out, put_in(cursor, ["backfill", sid, Access.key("acc", %{}), key], total)}
  end

  # --- cursor -------------------------------------------------------------------------------------------------------

  defp prune(cursor, now) do
    acc =
      for {k, [_, l, _] = v} <- cursor["acc"] || %{},
          is_integer(l) and l >= now - @acc_keep_ms,
          into: %{},
          do: {k, v}

    backfill =
      for {sid, b} <- cursor["backfill"] || %{}, b["next"] < b["to"], into: %{}, do: {sid, b}

    cursor |> Map.put("acc", acc) |> Map.put("backfill", backfill)
  end

  # read-modify-write of the stored cursor, so `backfill/4` and `cancel_backfill/2` never act on a stale copy
  defp update_cursor(%Integration{id: id}, fun) do
    Repo.transaction(fn ->
      fresh = Repo.get!(Integration, id)

      case fresh |> Ecto.Changeset.change(cursor: fun.(fresh.cursor || %{})) |> Repo.update() do
        {:ok, i} -> i
        {:error, e} -> Repo.rollback(e)
      end
    end)
  end

  @doc false
  # the poll's cursor over the stored one: a backfill entry requested or cancelled while the poll ran (stored entry
  # differs from the poll's `start`) wins over the poll's copy
  def merge_backfill(stored, start, cursor) do
    before = start["backfill"] || %{}
    now = stored["backfill"] || %{}
    ours = cursor["backfill"] || %{}

    backfill =
      for sid <- Enum.uniq(Map.keys(before) ++ Map.keys(now) ++ Map.keys(ours)),
          b = if(now[sid] == before[sid], do: ours[sid], else: now[sid]),
          b != nil,
          into: %{},
          do: {sid, b}

    Map.put(cursor, "backfill", backfill)
  end

  # --- the streams view (`railway_metrics.streams`) ------------------------------------------------------------------

  @doc """
  `railway_metrics.streams` of install `i`: every stream with its interval, the budget's stretch, the last run and
  its error, whether the budget throttles, per-replica grouping per service, watermarks and backfills in progress.
  """
  @spec view(Integration.t()) :: map()
  def view(%Integration{} = i) do
    cursor = i.cursor || %{}
    now = System.system_time(:millisecond)

    {ctx, rate} =
      case Integrations.resolved(i, nil) do
        {:ok, inst} ->
          {context(i, inst, now, nodes: []),
           Budget.state(Budget.key(inst.credentials["token"] || ""))}

        _ ->
          {context(i, %{config: i.config, credentials: %{}}, now, nodes: []), Budget.state("")}
      end

    {specs, throttled} = plan(ctx, cursor, rate.limit)

    %{
      throttled: throttled,
      budget: %{
        limit: rate.limit,
        remaining: rate.remaining,
        share: Keyword.get(ctx.copts, :share)
      },
      streams: Enum.map(specs, &stream_view(&1, cursor)),
      services: Enum.map(ctx.services, &service_view(&1, cursor))
    }
  end

  defp stream_view(s, cursor) do
    last = get_in(cursor, ["streams", s.name]) || %{}

    %{
      name: s.name,
      priority: s.priority,
      every_s: s.every_s,
      stretch: s.stretch,
      effective_s: s.every_s * s.stretch,
      calls: s.calls,
      last_run_at: iso_or_nil(last["at"]),
      error: last["error"]
    }
  end

  defp service_view(svc, cursor) do
    seen = get_in(cursor, ["services", svc.id]) || %{}
    pr = get_in(cursor, ["per_replica", svc.id])

    %{
      service_id: svc.id,
      name: seen["name"],
      env_id: svc.env_id,
      per_replica: if(is_map(pr), do: pr["ok"], else: nil),
      replicas: seen["replicas"],
      watermark: iso_or_nil(get_in(cursor, ["wm", "metrics:" <> svc.id])),
      backfill: backfill_view(get_in(cursor, ["backfill", svc.id]))
    }
  end

  defp backfill_view(%{"from" => f, "next" => n, "to" => t} = b) when t > f,
    do: %{
      days: b["days"],
      from: iso(f),
      to: iso(t),
      done_until: iso(n),
      progress: Float.round(min(1.0, (n - f) / (t - f)), 3)
    }

  defp backfill_view(_), do: nil

  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
  defp iso_or_nil(ms) when is_integer(ms), do: iso(ms)
  defp iso_or_nil(_), do: nil
end
