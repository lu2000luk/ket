defmodule Ket.Railway.Logs do
  @moduledoc """
  Railway log import (27 §16 idea 3, #573): the poller's `logs` stream copies the deploy logs (and, when asked, the
  build logs) of tracked services into `otel_logs` with `source = 'railway'`, off by default per service
  (`railway_services.update {logs, build_logs}`: log volume).

  - **Deploy logs** of the service's latest deployment (`deploymentLogs`), from the stream's watermark (10 minutes
    back at first sight or after a new deployment) to now, in pages of 500 oldest first, at most 5 pages a run;
    the next page starts at the last timestamp read. The watermark then stays 5 minutes behind now, so late lines
    are read again and dropped by the import's anti-join.
  - **Build logs** (`buildLogs`) of the latest deployment from its start, the same paging, until the deployment
    has left the build (`QUEUED`, `WAITING`, `BUILDING`, `INITIALIZING`) and a read came back short.
  - **Rows**: one OTLP log record per line (`severityText`, the body, Railway's attributes, `railway.replica_id`,
    `railway.log` = `deploy` | `build`), under a resource with `service.name` = the Railway service name and the
    `railway.*` names and ids, written by `Ket.Otel.Import.write/6` into the service's Ket env: the receiver's
    normalization (limits, the env's PII policy), the install as `integration_id` and a dedupe token per page.
  """
  alias Ket.Railway.Client

  @limit 500
  @pages 5
  @first_ms 10 * 60_000
  @overlap_ms 5 * 60_000
  @building ~w(QUEUED WAITING BUILDING INITIALIZING)
  @severity %{
    "trace" => 1,
    "debug" => 5,
    "info" => 9,
    "notice" => 10,
    "warn" => 13,
    "warning" => 13,
    "error" => 17,
    "err" => 17,
    "fatal" => 21,
    "critical" => 21
  }

  @doc "The services with an import turned on and the calls a run makes for them (one per log kind)."
  @spec calls(map()) :: non_neg_integer()
  def calls(ctx),
    do: Enum.count(ctx.services, & &1.logs) + Enum.count(ctx.services, & &1.build_logs)

  @doc """
  The stream: every service with `logs` or `build_logs` on. `ctx.log_sink` (`fn install, env_id, request, token ->
  {:ok, stats} | {:error, message}`) writes a page. `{:ok, cursor}` or the first error.
  """
  @spec stream(map(), map()) :: {:ok, map()} | {:error, term()}
  def stream(ctx, cursor) do
    ctx.services
    |> Enum.filter(&((&1.logs or &1.build_logs) and is_binary(&1.env_id)))
    |> Enum.reduce_while({:ok, cursor}, fn svc, {:ok, cur} ->
      case service(ctx, cur, svc, get_in(cur, ["services", svc.id, "deployment_id"])) do
        {:ok, cur} -> {:cont, {:ok, cur}}
        {:error, _} = e -> {:halt, e}
      end
    end)
  end

  defp service(_ctx, cursor, _svc, nil), do: {:ok, cursor}

  defp service(ctx, cursor, svc, dep) do
    with {:ok, cursor} <- if(svc.logs, do: deploy(ctx, cursor, svc, dep), else: {:ok, cursor}) do
      if svc.build_logs, do: build(ctx, cursor, svc, dep), else: {:ok, cursor}
    end
  end

  defp deploy(ctx, cursor, svc, dep) do
    st = get_in(cursor, ["logs", svc.id]) || %{}

    from =
      if st["deployment"] == dep and is_integer(st["wm"]), do: st["wm"], else: ctx.now - @first_ms

    with {:ok, last, full?} <- pages(ctx, cursor, svc, dep, :deployment_logs, from, "deploy") do
      wm = if full?, do: last, else: max(last || from, ctx.now - @overlap_ms)
      {:ok, put_in(cursor, [Access.key("logs", %{}), svc.id], %{"deployment" => dep, "wm" => wm})}
    end
  end

  defp build(ctx, cursor, svc, dep) do
    st = get_in(cursor, ["build_logs", svc.id]) || %{}

    if st["deployment"] == dep and st["done"] do
      {:ok, cursor}
    else
      from = if st["deployment"] == dep, do: st["wm"], else: nil

      with {:ok, last, full?} <- pages(ctx, cursor, svc, dep, :build_logs, from, "build") do
        status = get_in(cursor, ["services", svc.id, "deployment_status"])
        done = not full? and status not in @building

        {:ok,
         put_in(cursor, [Access.key("build_logs", %{}), svc.id], %{
           "deployment" => dep,
           "wm" => last || from,
           "done" => done
         })}
      end
    end
  end

  # up to @pages pages from `from` (nil: from the start); `{:ok, last_ts_ms | nil, full?}` (full: more may follow)
  defp pages(ctx, cursor, svc, dep, op, from, kind) do
    read = fn start -> page(ctx, cursor, svc, {dep, op, kind}, start) end

    Enum.reduce_while(1..@pages, {:ok, nil, false, from}, fn _n, {:ok, last, _full, start} ->
      case read.(start) do
        {:ok, nil, _full} -> {:halt, {:ok, last, false, start}}
        {:ok, newest, true} -> {:cont, {:ok, newest, true, newest}}
        {:ok, newest, false} -> {:halt, {:ok, newest, false, start}}
        {:error, _} = e -> {:halt, e}
      end
    end)
    |> case do
      {:ok, last, full?, _} -> {:ok, last, full?}
      {:error, _} = e -> e
    end
  end

  # one read from `start` (nil: the beginning), written: `{:ok, newest_ts_ms | nil, full?}`
  defp page(ctx, cursor, svc, {dep, op, kind}, start) do
    vars = %{
      "deploymentId" => dep,
      "startDate" => start && iso(start),
      "endDate" => iso(ctx.now),
      "limit" => @limit
    }

    with {:ok, data, _} <- Client.run(ctx.conn, op, vars, ctx.copts),
         lines = data |> Map.values() |> List.first() |> List.wrap() |> sort(),
         :ok <- write(ctx, cursor, svc, dep, lines, kind) do
      newest = lines |> List.last() |> then(&(&1 && ts(&1["timestamp"])))
      full? = length(lines) >= @limit
      oldest = lines |> List.first() |> then(&(&1 && ts(&1["timestamp"])))

      # shortcut: a full page inside one millisecond would be re-read forever (startDate is inclusive), so skip
      # past it and lose that millisecond's remaining lines; use Railway's cursor if that ever matters
      {:ok, if(full? and newest == oldest, do: newest + 1, else: newest), full?}
    end
  end

  defp sort(lines), do: Enum.sort_by(lines, &(ts(&1["timestamp"]) || 0))

  defp write(_ctx, _cursor, _svc, _dep, [], _kind), do: :ok

  defp write(ctx, cursor, svc, dep, lines, kind) do
    request = request(cursor, svc, dep, lines, kind)
    first = ts(hd(lines)["timestamp"])
    last = ts(List.last(lines)["timestamp"])
    token = "railway-logs:#{kind}:#{dep}:#{first}:#{last}:#{length(lines)}"

    case ctx.log_sink.(ctx.install, svc.env_id, request, token) do
      {:ok, _} -> :ok
      {:error, m} -> {:error, Ket.Error.new(:upstream_error, "log import: #{m}")}
    end
  end

  @doc "One page of Railway log lines as an OTLP/JSON logs export request (`Ket.Otel.Import.write/6` input)."
  @spec request(map(), map(), String.t(), [map()], String.t()) :: map()
  def request(cursor, svc, dep, lines, kind) do
    name = get_in(cursor, ["services", svc.id, "name"]) || svc.id

    resource =
      [
        {"service.name", name},
        {"railway.service", name},
        {"railway.service_id", svc.id},
        {"railway.project", get_in(cursor, ["names", "projects", svc.project_id])},
        {"railway.environment", get_in(cursor, ["names", "environments", svc.environment_id])},
        {"railway.deployment_id", dep}
      ]
      |> attrs()

    %{
      "resourceLogs" => [
        %{
          "resource" => %{"attributes" => resource},
          "scopeLogs" => [
            %{
              "scope" => %{"name" => "railway"},
              "logRecords" => Enum.map(lines, &record(&1, kind))
            }
          ]
        }
      ]
    }
  end

  defp record(line, kind) do
    sev = line["severity"] |> to_string() |> String.downcase()
    ns = (ts(line["timestamp"]) || 0) * 1_000_000

    extra =
      for %{"key" => k, "value" => v} <- line["attributes"] || [],
          is_binary(k) and k != "",
          do: {k, v}

    %{
      "timeUnixNano" => Integer.to_string(ns),
      "observedTimeUnixNano" => Integer.to_string(ns),
      "severityText" => if(sev == "", do: "info", else: sev),
      "severityNumber" => Map.get(@severity, sev, 9),
      "body" => %{"stringValue" => to_string(line["message"])},
      "attributes" =>
        attrs(
          [
            {"railway.log", kind},
            {"railway.replica_id", get_in(line, ["tags", "deploymentInstanceId"])}
          ] ++
            extra
        )
    }
  end

  defp attrs(pairs),
    do:
      for(
        {k, v} <- pairs,
        v not in [nil, ""],
        do: %{"key" => k, "value" => %{"stringValue" => to_string(v)}}
      )

  # Railway's `timestamp` (ISO 8601) as Unix ms
  defp ts(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> DateTime.to_unix(dt, :millisecond)
      _ -> nil
    end
  end

  defp ts(_), do: nil

  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
end
