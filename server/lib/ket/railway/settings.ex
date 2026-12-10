defmodule Ket.Railway.Settings do
  @moduledoc """
  Recommended deploy settings and vertical limits of Ket's Railway service (27 §16 ideas 5 and 6, #573), through
  the instance connection.

  `check/2` reads a tracked service's instance settings (`KetServiceSettings`) and volumes and compares them with
  what replicas and deploys need:

  | key | Railway field | recommended |
  |---|---|---|
  | `healthcheck_path` | `healthcheckPath` | `/_health/ready` (answered on the public port on Railway, 27 §4) |
  | `draining_seconds` | `drainingSeconds` | ≥ 30 (a stopping replica flushes its WAL) |
  | `overlap_seconds` | `overlapSeconds` | ≥ 20 |
  | `restart_policy` | `restartPolicyType` | `ALWAYS` |
  | `sleep` | `sleepApplication` | off |
  | `tracing` | `tracingEnabled` | on (edge spans, 27 §10.3) |
  | `volume` | the service's volume | none while replicas > 1 (shown only: Ket does not detach volumes) |

  `apply_recommended/3` applies the chosen keys (default every failing one Ket can change) to Ket's own service, or
  to another tracked service whose writes are allowed (`allow_writes`, §16 idea 8, #574), in one
  `serviceInstanceUpdate`. `update_limits/2` sets vCPUs and memory with `serviceInstanceLimitsUpdate`, on the same
  services. Railway applies both on the next
  deploy **[verify]**.
  """
  alias Ket.Error
  alias Ket.Integrations
  alias Ket.Integrations.Integration
  alias Ket.Railway.{Client, Env, Kind, Services}

  @health "/_health/ready"
  @keys ~w(healthcheck_path draining_seconds overlap_seconds restart_policy sleep tracing volume)

  @doc "The check keys, in order."
  @spec keys() :: [String.t()]
  def keys, do: @keys

  @doc """
  The checks of service `sid` (nil: Ket's own) of install `i`: `{:ok, %{service_id, service, replicas,
  config_as_code, checks: [%{key, field, current, recommended, ok, applicable}]}}`.
  """
  @spec check(Integration.t(), String.t() | nil) :: {:ok, map()} | {:error, Error.t()}
  def check(%Integration{} = i, sid) do
    with {:ok, sid} <- service(i, sid),
         {:ok, conn} <- conn(i),
         env = env_of(i, sid),
         {:ok, %{"serviceInstance" => si}, _} <-
           Client.run(conn, :service_settings, %{"environmentId" => env, "serviceId" => sid}),
         {:ok, volume} <- volume(conn, env, sid) do
      {:ok, view(si, sid, volume)}
    end
  end

  defp view(si, sid, volume) do
    replicas = si["numReplicas"] || 1

    %{
      service_id: sid,
      service: si["serviceName"],
      replicas: replicas,
      config_as_code: si["usesConfigAsCode"] == true,
      checks: [
        row(
          "healthcheck_path",
          "healthcheckPath",
          si["healthcheckPath"],
          @health,
          si["healthcheckPath"] == @health
        ),
        row(
          "draining_seconds",
          "drainingSeconds",
          si["drainingSeconds"],
          30,
          at_least?(si["drainingSeconds"], 30)
        ),
        row(
          "overlap_seconds",
          "overlapSeconds",
          si["overlapSeconds"],
          20,
          at_least?(si["overlapSeconds"], 20)
        ),
        row(
          "restart_policy",
          "restartPolicyType",
          si["restartPolicyType"],
          "ALWAYS",
          si["restartPolicyType"] == "ALWAYS"
        ),
        row(
          "sleep",
          "sleepApplication",
          si["sleepApplication"] == true,
          false,
          si["sleepApplication"] != true
        ),
        row(
          "tracing",
          "tracingEnabled",
          si["tracingEnabled"] == true,
          true,
          si["tracingEnabled"] == true
        ),
        %{row("volume", nil, volume, nil, volume == nil or replicas <= 1) | applicable: false}
      ]
    }
  end

  defp row(key, field, current, recommended, ok),
    do: %{
      key: key,
      field: field,
      current: current,
      recommended: recommended,
      ok: ok,
      applicable: true
    }

  defp at_least?(v, min), do: is_integer(v) and v >= min

  @doc """
  Applies `keys` (nil: every failing applicable check) to service `sid` (nil: Ket's own; another needs
  `allow_writes`) in one `serviceInstanceUpdate`: `{:ok, %{applied: [key], input: railway_input, before: view,
  changes}}`; nothing is sent when all pass.
  """
  @spec apply_recommended(Integration.t(), [String.t()] | nil, String.t() | nil) ::
          {:ok, map()} | {:error, Error.t()}
  def apply_recommended(%Integration{} = i, keys, sid \\ nil) do
    with {:ok, sid} <- writable(i, sid),
         {:ok, before} <- check(i, sid),
         {:ok, chosen} <- chosen(before.checks, keys),
         input = Map.new(chosen, &{&1.field, &1.recommended}),
         :ok <- update(i, sid, input) do
      {:ok,
       %{
         applied: Enum.map(chosen, & &1.key),
         input: input,
         before: before,
         changes: Map.new(chosen, &{&1.key, [&1.current, &1.recommended]})
       }}
    end
  end

  defp chosen(checks, nil), do: {:ok, Enum.filter(checks, &(&1.applicable and not &1.ok))}

  defp chosen(checks, keys) do
    case keys -- Enum.map(Enum.filter(checks, & &1.applicable), & &1.key) do
      [] ->
        {:ok, Enum.filter(checks, &(&1.key in keys))}

      bad ->
        {:error,
         Error.new(:invalid_input, "these settings cannot be applied: #{Enum.join(bad, ", ")}", %{
           keys: bad
         })}
    end
  end

  defp update(_i, _sid, input) when input == %{}, do: :ok

  defp update(i, sid, input) do
    with {:ok, conn} <- conn(i),
         {:ok, _, _} <-
           Client.run(conn, :service_instance_update, %{
             "serviceId" => sid,
             "environmentId" => env_of(i, sid),
             "input" => input
           }),
         do: :ok
  end

  @doc """
  Sets the vertical limits of Ket's own service, or of `attrs.service_id` when its writes are allowed: `attrs`
  `vcpus`, `memory_gb` (at least one). `{:ok, %{service_id, vcpus, memory_gb}}`.
  """
  @spec update_limits(Integration.t(), map()) :: {:ok, map()} | {:error, Error.t()}
  def update_limits(%Integration{} = i, attrs) do
    vcpus = attrs[:vcpus]
    memory = attrs[:memory_gb]

    with :ok <- some(vcpus, memory),
         {:ok, sid} <- writable(i, attrs[:service_id]),
         {:ok, conn} <- conn(i),
         input =
           %{"environmentId" => env_of(i, sid)}
           |> put("vCPUs", vcpus)
           |> put("memoryGB", memory),
         {:ok, _, _} <-
           Client.run(conn, :limits_update, %{"input" => Map.put(input, "serviceId", sid)}) do
      {:ok, %{service_id: sid, vcpus: vcpus, memory_gb: memory}}
    end
  end

  defp some(nil, nil), do: {:error, Error.new(:invalid_input, "give vcpus, memory_gb or both")}
  defp some(_v, _m), do: :ok

  defp put(map, _k, nil), do: map
  defp put(map, k, v), do: Map.put(map, k, v)

  # --- helpers --------------------------------------------------------------------------------------------------------

  defp own(i) do
    case Env.current() do
      %{service_id: sid} when is_binary(sid) ->
        if Ket.Railway.setting("railway.connection_id") == i.id,
          do: {:ok, sid},
          else: not_own()

      _ ->
        {:error,
         Error.new(:conflict, "Ket does not run on Railway here", %{reason: "not_on_railway"})}
    end
  end

  defp not_own,
    do:
      {:error,
       Error.new(:conflict, "only the instance connection changes Ket's own service", %{
         reason: "not_instance_connection"
       })}

  defp writable(i, nil), do: own(i)

  defp writable(i, sid) do
    if Ket.Railway.own?(i.id, sid) do
      {:ok, sid}
    else
      with {:ok, _} <- Services.writable(i, sid), do: {:ok, sid}
    end
  end

  defp env_of(i, sid), do: Services.location(i, sid).environment_id

  defp service(i, nil), do: own(i)

  defp service(i, sid) do
    if sid in (i.config["services"] || []),
      do: {:ok, sid},
      else: {:error, Error.new(:not_found, "service #{sid} is not tracked")}
  end

  defp conn(i) do
    with {:ok, inst} <- Integrations.resolved(i, nil), do: {:ok, Kind.conn(inst)}
  end

  defp volume(conn, env, sid) do
    case Client.run(conn, :volumes, %{"environmentId" => env}) do
      {:ok, data, _} ->
        vi =
          Enum.find_value(get_in(data, ["environment", "volumeInstances", "edges"]) || [], fn
            %{"node" => %{"serviceId" => ^sid} = n} -> n
            _ -> nil
          end)

        {:ok, vi && (get_in(vi, ["volume", "name"]) || vi["mountPath"])}

      {:error, %Error{details: %{reason: "not_authorized"}}} ->
        {:ok, nil}

      {:error, _} = e ->
        e
    end
  end
end
