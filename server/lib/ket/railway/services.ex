defmodule Ket.Railway.Services do
  @moduledoc """
  Tracked Railway services of a `railway` install (27 §6.1): `railway_services.list`, `track`, `untrack` and
  `update`. A tracked service is a Railway service id in the install's `config.services` plus its Ket env in
  `config.service_envs` and its settings in `config.service_settings`: `sample_s` (10..300, default 30),
  `http_metrics` and `volumes` (default true), `measurements` (a subset of `Ket.Railway.Mapping.measurements/0`;
  default all), `logs` and `build_logs` (the log import of #573, default false), `allow_writes` (#574, default false:
  Ket may scale the service and change its settings and limits, 27 §16 idea 8; setting it needs
  `integrations:admin`), and `project_id` / `environment_id` when a workspace or account token tracks a service
  outside the install's own project and environment. Ket's own service is always tracked by the instance connection: it cannot
  be untracked. At most 50 per install. Tracking queues a backfill (default 7 days) and a poll.
  """
  alias Ket.Error
  alias Ket.Integrations
  alias Ket.Integrations.Integration
  alias Ket.Railway.{Client, Env, Kind, Mapping, Monitors, Poller}

  @max 50

  @doc "The services of the install: every one its token sees in its project, tracked or not, with their state."
  @spec list(Integration.t()) :: {:ok, map()}
  def list(%Integration{} = i) do
    {seen, reachable} = visible(i)
    tracked = i.config["services"] || []
    known = (i.cursor || %{})["services"] || %{}

    ids = Enum.uniq(tracked ++ Enum.map(seen, & &1.id))
    names = Map.new(seen, &{&1.id, &1.name})

    {:ok,
     %{
       reachable: reachable,
       services:
         Enum.map(ids, &entry(i, &1, names[&1] || get_in(known, [&1, "name"]), &1 in tracked))
     }}
  end

  defp visible(i) do
    with {:ok, inst} <- Integrations.resolved(i, nil),
         pid when is_binary(pid) <- i.config["project_id"],
         {:ok, %{"project" => p}, _} <- Client.run(Kind.conn(inst), :project, %{"id" => pid}) do
      {for(
         %{"node" => n} <- get_in(p, ["services", "edges"]) || [],
         do: %{id: n["id"], name: n["name"]}
       ), true}
    else
      _ -> {[], false}
    end
  end

  @doc "One service as the Ops show it: tracking state, env, settings, monitor and what the poller saw."
  @spec entry(Integration.t(), String.t(), String.t() | nil, boolean()) :: map()
  def entry(i, sid, name, tracked?) do
    seen = get_in(i.cursor || %{}, ["services", sid]) || %{}
    env_id = entry_env(i, sid, tracked?)

    %{
      service_id: sid,
      name: name || seen["name"],
      tracked: tracked?,
      own: own?(i, sid),
      env_id: env_id,
      region: seen["region"],
      replicas: seen["replicas"],
      deployment_status: seen["deployment_status"],
      per_replica: get_in(i.cursor || %{}, ["per_replica", sid, "ok"])
    }
    |> Map.merge(settings_view(i, sid))
    |> Map.merge(monitor_view(tracked? && env_id && service_monitor(env_id, sid)))
  end

  defp entry_env(i, sid, tracked?),
    do: (i.config["service_envs"] || %{})[sid] || if(tracked?, do: Poller.default_env(i))

  defp service_monitor(env_id, sid),
    do: Enum.find(Monitors.group(env_id, sid), &(Monitors.kind(&1) == "service"))

  defp settings_view(i, sid) do
    s = settings(i, sid)

    %{
      sample_s: s["sample_s"] || 30,
      http_metrics: s["http_metrics"] != false,
      volumes: s["volumes"] != false,
      measurements: s["measurements"] || Mapping.measurements(),
      logs: s["logs"] == true,
      build_logs: s["build_logs"] == true,
      allow_writes: s["allow_writes"] == true,
      project_id: s["project_id"] || i.config["project_id"],
      environment_id: s["environment_id"] || i.config["environment_id"]
    }
  end

  defp monitor_view(%{} = sm), do: %{monitor_id: sm.id, monitor: sm.name, state: sm.state}
  defp monitor_view(_none), do: %{monitor_id: nil, monitor: nil, state: nil}

  @doc """
  The Railway project and environment of tracked service `sid` of `i` (its own settings, else the install's), when
  Ket may write to it (27 §16 idea 8): `{:ok, %{project_id, environment_id}}`, `not_found` when it is not tracked,
  `conflict` (reason `writes_off`) until `allow_writes` is set. Ket's own service needs no flag.
  """
  @spec writable(Integration.t(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def writable(%Integration{} = i, sid) do
    s = settings(i, sid)

    cond do
      sid not in (i.config["services"] || []) ->
        {:error, Error.new(:not_found, "service #{sid} is not tracked")}

      s["allow_writes"] != true and not own?(i, sid) ->
        {:error,
         Error.new(
           :conflict,
           "Writes to service #{sid} are off: turn on allow_writes with railway_services.update",
           %{reason: "writes_off"}
         )}

      true ->
        {:ok, location(i, sid)}
    end
  end

  @doc "The Railway project and environment of service `sid` of `i`: its own settings, else the install's."
  @spec location(Integration.t(), String.t()) :: %{project_id: term(), environment_id: term()}
  def location(%Integration{} = i, sid) do
    s = settings(i, sid)

    %{
      project_id: s["project_id"] || i.config["project_id"],
      environment_id: s["environment_id"] || i.config["environment_id"]
    }
  end

  defp settings(i, sid) do
    case (i.config["service_settings"] || %{})[sid] do
      %{} = s -> s
      _ -> %{}
    end
  end

  defp own?(i, sid) do
    case Env.current() do
      %{service_id: ^sid} -> Ket.Railway.setting("railway.connection_id") == i.id
      _ -> false
    end
  end

  @doc """
  Tracks `sid` (or changes it when tracked): `attrs` `env_id`, `sample_s`, `http_metrics`, `volumes`,
  `measurements`, `logs`, `build_logs`, `allow_writes`, `project_id`, `environment_id`, `backfill_days` (0..30,
  default 7). `{:ok, install, changes}`.
  """
  @spec track(Integration.t(), String.t(), map(), integer()) ::
          {:ok, Integration.t(), map()} | {:error, Error.t()}
  def track(%Integration{} = i, sid, attrs, now) do
    services = i.config["services"] || []

    cond do
      sid in services ->
        update(i, sid, attrs)

      length(services) >= @max ->
        {:error, Error.new(:conflict, "an install tracks at most #{@max} services")}

      true ->
        with {:ok, i, changes} <- save(i, sid, attrs, services ++ [sid]) do
          {:ok, i} = backfill(i, sid, attrs[:backfill_days] || 7, now)
          Poller.enqueue(i.id)
          {:ok, i, Map.put(changes, :tracked, [nil, sid])}
        end
    end
  end

  defp backfill(i, sid, days, now) when days > 0, do: Poller.backfill(i, [sid], days, now)
  defp backfill(i, _sid, _days, _now), do: {:ok, i}

  @doc "Changes a tracked service's settings (`track/4` attrs but `backfill_days`)."
  @spec update(Integration.t(), String.t(), map()) ::
          {:ok, Integration.t(), map()} | {:error, Error.t()}
  def update(%Integration{} = i, sid, attrs) do
    if sid in (i.config["services"] || []),
      do: save(i, sid, attrs, i.config["services"]),
      else: {:error, Error.new(:not_found, "service #{sid} is not tracked")}
  end

  @doc "Stops tracking `sid`: its monitors retire (deleted after `railway.retired_keep`), its backfill stops."
  @spec untrack(Integration.t(), String.t()) ::
          {:ok, Integration.t(), map()} | {:error, Error.t()}
  def untrack(%Integration{} = i, sid) do
    services = i.config["services"] || []

    cond do
      sid not in services ->
        {:error, Error.new(:not_found, "service #{sid} is not tracked")}

      own?(i, sid) ->
        {:error,
         Error.new(:conflict, "Ket's own service stays tracked while Railway is connected", %{
           reason: "own_service"
         })}

      true ->
        drop(i, sid, services)
    end
  end

  defp drop(i, sid, services) do
    env_id = (i.config["service_envs"] || %{})[sid] || Poller.default_env(i)

    config = %{
      "services" => List.delete(services, sid),
      "service_envs" => Map.delete(i.config["service_envs"] || %{}, sid),
      "service_settings" => Map.delete(i.config["service_settings"] || %{}, sid)
    }

    with {:ok, i, _} <- Integrations.update(scope(i), i.id, %{config: config}) do
      if env_id, do: Monitors.retire_group(env_id, sid)
      {:ok, i} = Poller.cancel_backfill(i, [sid])
      {:ok, i, %{tracked: [sid, nil]}}
    end
  end

  defp save(i, sid, attrs, services) do
    with :ok <- check_env(i, attrs[:env_id]),
         :ok <- check_measurements(attrs[:measurements]) do
      old = settings(i, sid)
      old_env = (i.config["service_envs"] || %{})[sid]

      new =
        old
        |> put(attrs, :sample_s)
        |> put(attrs, :http_metrics)
        |> put(attrs, :volumes)
        |> put(attrs, :measurements)
        |> put(attrs, :logs)
        |> put(attrs, :build_logs)
        |> put(attrs, :allow_writes)
        |> put(attrs, :project_id)
        |> put(attrs, :environment_id)

      envs = i.config["service_envs"] || %{}
      envs = if attrs[:env_id], do: Map.put(envs, sid, attrs[:env_id]), else: envs

      config = %{
        "services" => services,
        "service_envs" => envs,
        "service_settings" => Map.put(i.config["service_settings"] || %{}, sid, new)
      }

      with {:ok, i, _} <- Integrations.update(scope(i), i.id, %{config: config}) do
        moved(i, sid, old_env, attrs[:env_id])
        {:ok, i, %{service: [sid, sid], settings: [old, new], env_id: [old_env, envs[sid]]}}
      end
    end
  end

  # monitors in the env the service leaves would otherwise stay live forever
  defp moved(_i, _sid, _old, nil), do: :ok

  defp moved(i, sid, old, new) do
    case old || Poller.default_env(i) do
      from when is_binary(from) and from != new -> Monitors.retire_group(from, sid)
      _ -> :ok
    end
  end

  defp put(map, attrs, key) do
    case Map.fetch(attrs, key) do
      {:ok, nil} -> map
      {:ok, v} -> Map.put(map, Atom.to_string(key), v)
      :error -> map
    end
  end

  # the install's own level, so `Integrations.update/3` changes the install itself
  defp scope(i), do: %{org_id: i.org_id, project_id: i.project_id, env_id: i.env_id}

  defp check_env(_i, nil), do: :ok

  defp check_env(i, env_id) do
    with %{} = env <- Ket.Tenancy.get_environment(env_id),
         %{org_id: org} when org == i.org_id <- Ket.Tenancy.get_project(env.project_id) do
      :ok
    else
      _ -> {:error, Error.new(:invalid_input, "env_id is not an environment of this org")}
    end
  end

  defp check_measurements(nil), do: :ok

  defp check_measurements(list) when is_list(list) do
    case list -- Mapping.measurements() do
      [] -> :ok
      bad -> {:error, Error.new(:invalid_input, "unknown measurements", %{measurements: bad})}
    end
  end
end
