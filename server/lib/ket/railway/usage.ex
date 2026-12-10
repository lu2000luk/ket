defmodule Ket.Railway.Usage do
  @moduledoc """
  Railway usage and cost (27 §16 idea 2, #573): the poller's hourly `usage` stream and `railway_usage.get`.

  Per Railway project of the install's tracked services, one `KetUsage` call reads the month-to-date usage grouped
  by service and the month-end estimate (`usage` and `estimatedUsage`, CPU, memory, egress, volume and backups);
  `Ket.Railway.Mapping.usage/4` prices them and makes the KRM series (`railway.usage`, `railway.cost.current`,
  `railway.cost.estimated`, `railway.usage.estimated`), written like every Railway series. The summary per project
  (`current_usd`, `estimated_usd`, per measurement and per service) lives in the install's cursor under `usage`:
  `railway_usage.get` shows it and the `railway.cost` alert metric reads `estimated_usd`.
  """
  alias Ket.Error
  alias Ket.Integrations
  alias Ket.Integrations.Integration
  alias Ket.Railway.{Client, Mapping, Poller}

  @doc "How many calls the stream makes per run: one per Railway project of the tracked services."
  @spec calls(map()) :: non_neg_integer()
  def calls(ctx), do: ctx.services |> Enum.map(& &1.project_id) |> Enum.uniq() |> length()

  @doc """
  The stream (`Ket.Railway.Poller`): reads every project, writes its series through `write` (`fn cursor, series ->
  {:ok, cursor} | {:error, e}`) and keeps the summary. `{:ok, cursor}` or the first error.
  """
  @spec stream(map(), map(), (map(), [map()] -> {:ok, map()} | {:error, term()})) ::
          {:ok, map()} | {:error, term()}
  def stream(ctx, cursor, write) do
    ctx.services
    |> Enum.group_by(& &1.project_id)
    |> Enum.reduce_while({:ok, cursor}, fn {pid, svcs}, {:ok, cur} ->
      with {:ok, %{} = data} <- read(ctx.conn, pid, ctx.now, ctx.copts),
           {series, summary} = map(cur, pid, svcs, data, ctx.now),
           {:ok, cur} <- write.(cur, series) do
        {:cont, {:ok, keep(cur, pid, summary, ctx.now)}}
      else
        {:ok, nil} -> {:cont, {:ok, cur}}
        {:error, _} = e -> {:halt, e}
      end
    end)
  end

  defp read(conn, pid, now, copts) do
    vars = %{"projectId" => pid, "startDate" => month_start(now), "endDate" => iso(now)}

    case Client.run(conn, :usage, vars, copts) do
      {:ok, data, _} -> {:ok, data}
      # a token that cannot read usage (a project token, 27 §5.2 `can.usage`): nothing to read, not a failure
      {:error, %Error{details: %{reason: "not_authorized"}}} -> {:ok, nil}
      {:error, _} = e -> e
    end
  end

  defp map(cursor, pid, svcs, data, now) do
    project = get_in(cursor, ["names", "projects", pid])
    info = Map.new(svcs, &{&1.id, info(cursor, &1, project)})
    anchor = Enum.find(svcs, & &1.own) || hd(svcs)
    Mapping.usage(data, info, info[anchor.id], now)
  end

  defp info(cursor, svc, project),
    do: %{
      id: svc.id,
      name: get_in(cursor, ["services", svc.id, "name"]),
      project: project,
      environment: get_in(cursor, ["names", "environments", svc.environment_id]),
      region: get_in(cursor, ["services", svc.id, "region"])
    }

  defp keep(cursor, pid, summary, now) do
    entry =
      Map.merge(summary, %{
        "at" => now,
        "period_start" => month_start(now),
        "project_name" => get_in(cursor, ["names", "projects", pid])
      })

    put_in(cursor, [Access.key("usage", %{}), pid], entry)
  end

  @doc """
  `railway_usage.get` of install `i`: each project's last read (`refresh: true` reads them now, on-demand budget,
  and keeps the result). `{:ok, %{projects: [...]}}`.
  """
  @spec get(Integration.t(), boolean()) :: {:ok, map()} | {:error, Error.t()}
  def get(%Integration{} = i, refresh?) do
    with {:ok, i} <- if(refresh?, do: refresh(i), else: {:ok, i}) do
      names = get_in(i.cursor || %{}, ["services"]) || %{}
      usage = (i.cursor || %{})["usage"] || %{}
      {:ok, %{projects: for({pid, u} <- Enum.sort(usage), do: project(pid, u, names))}}
    end
  end

  defp project(pid, u, names),
    do: %{
      project_id: pid,
      project: u["project_name"],
      period_start: u["period_start"],
      read_at: iso_or_nil(u["at"]),
      current_usd: round2(u["current_usd"]),
      estimated_usd: round2(u["estimated_usd"]),
      measurements: Enum.map(u["measurements"] || [], &measurement/1),
      services:
        for(
          {sid, usd} <- Enum.sort(u["services"] || %{}),
          do: %{service_id: sid, service: get_in(names, [sid, "name"]), current_usd: round2(usd)}
        )
    }

  defp measurement(m),
    do: %{
      measurement: m["measurement"],
      unit: m["unit"],
      current: m["current"],
      current_usd: round2(m["current_usd"]),
      estimated: m["estimated"],
      estimated_usd: round2(m["estimated_usd"])
    }

  # one on-demand read of every project, written and kept like the stream's
  defp refresh(i) do
    with {:ok, inst} <- Integrations.resolved(i, nil) do
      ctx = Poller.context(i, inst, System.system_time(:millisecond), nodes: [])
      ctx = %{ctx | copts: [class: :on_demand]}

      with {:ok, cursor} <- stream(ctx, i.cursor || %{}, &Poller.write_series(ctx, &1, &2)) do
        i |> Ecto.Changeset.change(cursor: cursor) |> Ket.Repo.update()
      end
    end
  end

  defp month_start(now) do
    %{year: y, month: m} = DateTime.from_unix!(now, :millisecond)
    Date.new!(y, m, 1) |> DateTime.new!(~T[00:00:00], "Etc/UTC") |> DateTime.to_iso8601()
  end

  defp round2(nil), do: nil
  defp round2(v) when is_number(v), do: Float.round(v * 1.0, 2)

  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
  defp iso_or_nil(ms) when is_integer(ms), do: iso(ms)
  defp iso_or_nil(_), do: nil
end
