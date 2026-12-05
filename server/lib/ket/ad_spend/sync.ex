defmodule Ket.AdSpend.Sync do
  @moduledoc """
  Runs of spend sources (22 §9.2–§9.4): the shape #243's import framework will absorb (one run, its window or
  cursor, stats, the source's cursor and status).

    * **sync** of an `integration` source: every account (the source's, or all the install reaches) is fetched
      for the window `[last_synced_day − restatement_days, today]` (the last 30 days on the first sync); only when
      every account answered are the rows written, replacing the source's rows of the whole window, so a partial
      answer never loses rows. `last_synced_day` moves to today.
    * **sync** of a `sheet` source: a conditional GET (`If-None-Match`, `If-Modified-Since`; a body with the same
      SHA-256 is skipped too), read with the column map, replacing the dates the file holds.
    * **backfill**: month windows from `cursor.next`, each written before the cursor moves on, so a failed run
      resumes where it stopped (`Ket.AdSpend.backfill/4` with `resume`).
    * a **script** source has no run of its own: `run_script/2` runs its cron job now.

  A failed sync counts `failures` (3 in a row: `failing`), keeps the last error and fires `ad_spend.sync_failed`
  (once per source and day).
  """
  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ket.{AdSpend, Error, Repo, Webhooks}
  alias Ket.AdSpend.{Files, Rows, Run, Source, Store}
  alias Ket.Integrations.AdSpend, as: Kinds
  alias Ket.Scripts.Schedules

  @first_days 30
  @fail_after 3

  @doc "Performs run `run_id` (the `Ket.AdSpend.Jobs.Run` job)."
  @spec perform(String.t()) :: :ok
  def perform(run_id) do
    with %Run{status: "running"} = run <- Repo.get(Run, run_id),
         %Source{} = s <- Repo.get(Source, run.source_id) do
      result =
        try do
          run(run, s)
        rescue
          e ->
            Logger.error(
              "ad spend run #{run.id} crashed: #{Exception.format(:error, e, __STACKTRACE__)}"
            )

            {:error, "internal error", %{}}
        end

      record(result, run, s)
    end

    :ok
  end

  defp run(%Run{kind: "sync"}, %Source{kind: "integration"} = s) do
    today = Date.utc_today()

    from =
      if s.last_synced_day,
        do: Date.add(s.last_synced_day, -s.restatement_days),
        else: Date.add(today, -(@first_days - 1))

    with {:ok, rows, stats} <- fetch(s, from, today),
         {:ok, n} <- write(s, rows, {:window, from, today}) do
      AdSpend.touch(s, [%{date: today}])
      {:ok, Map.merge(stats, %{"written" => n, "from" => iso(from), "to" => iso(today)}), %{}}
    end
  end

  defp run(%Run{kind: "sync"}, %Source{kind: "sheet"} = s), do: sheet(s)

  defp run(%Run{kind: "backfill"} = run, %Source{kind: "integration"} = s), do: backfill(run, s)

  defp run(%Run{kind: kind}, s), do: {:error, "a #{s.kind} source has no #{kind} run", %{}}

  # --- integration --------------------------------------------------------------------------------------------------

  defp fetch(s, from, to) do
    with {:ok, inst} <- install(s),
         {:ok, accounts} <- accounts(s, inst) do
      req = %{
        from: from,
        to: to,
        level: s.level,
        api_version: s.api_version,
        conversions: s.conversions || %{}
      }

      Enum.reduce_while(
        accounts,
        {:ok, [], %{"accounts" => length(accounts)}},
        &fetch_account(inst, req, &1, &2)
      )
    end
  end

  defp fetch_account(inst, req, acct, {:ok, rows, stats}) do
    case Kinds.fetch(inst, Map.put(req, :account, acct)) do
      {:ok, got, st} ->
        {:cont, {:ok, rows ++ got, Map.merge(stats, st, fn _k, a, b -> add(a, b) end)}}

      {:error, msg} ->
        {:halt, {:error, "account #{acct}: #{msg}", stats}}
    end
  end

  defp add(a, b) when is_number(a) and is_number(b), do: a + b
  defp add(_a, b), do: b

  defp install(s) do
    case AdSpend.install(s) do
      {:ok, inst} -> {:ok, inst}
      {:error, %Error{message: m}} -> {:error, m, %{}}
    end
  end

  defp accounts(%Source{accounts: [_ | _] = list}, _inst), do: {:ok, list}

  defp accounts(s, inst) do
    case Kinds.accounts(inst, api_version: s.api_version) do
      {:ok, []} -> {:error, "the install reaches no ad account", %{}}
      {:ok, list} -> {:ok, Enum.map(list, & &1.id)}
      {:error, msg} -> {:error, msg, %{}}
    end
  end

  defp write(s, rows, replace) do
    {ok, rejected} = Rows.normalize(rows, AdSpend.defaults(s), Rows.fx(s.env_id))

    case Store.write(s.env_id, s.id, ok, replace) do
      {:ok, n} when rejected == [] ->
        {:ok, n}

      {:ok, _n} ->
        {:error, "#{length(rejected)} rows rejected: #{hd(rejected).reason}",
         %{"rejected" => length(rejected)}}

      {:error, %Error{message: m}} ->
        {:error, m, %{}}
    end
  end

  defp backfill(run, s) do
    to = Date.from_iso8601!(run.params["to"])
    next = Date.from_iso8601!(run.cursor["next"] || run.params["from"])
    loop(run, s, next, to, run.stats || %{})
  end

  defp loop(run, s, next, to, stats) do
    if Date.after?(next, to) do
      AdSpend.touch(s, [])
      {:ok, stats, %{}}
    else
      stop = Enum.min([Date.end_of_month(next), to], Date)

      with {:ok, rows, st} <- fetch(s, next, stop),
           {:ok, n} <- write(s, rows, {:window, next, stop}) do
        stats = window_done(run, stats, st, n, stop)
        loop(run, s, Date.add(stop, 1), to, stats)
      else
        {:error, msg, st} -> {:error, "#{iso(next)}..#{iso(stop)}: #{msg}", Map.merge(stats, st)}
      end
    end
  end

  # a backfill window is written: its stats and the resume cursor go on the run
  defp window_done(run, stats, st, n, stop) do
    stats =
      stats
      |> Map.merge(st, fn _k, a, b -> add(a, b) end)
      |> Map.update("written", n, &(&1 + n))
      |> Map.update("windows", 1, &(&1 + 1))

    Repo.update_all(from(r in Run, where: r.id == ^run.id),
      set: [cursor: %{"next" => iso(Date.add(stop, 1))}, stats: stats]
    )

    stats
  end

  # --- sheet --------------------------------------------------------------------------------------------------------

  defp sheet(s) do
    cur = s.cursor || %{}

    headers =
      [{"if-none-match", cur["etag"]}, {"if-modified-since", cur["last_modified"]}]
      |> Enum.reject(fn {_, v} -> is_nil(v) end)

    egress = [timeout: 60_000, max_body: 50 * 1_048_576, overflow: :error] ++ allow()

    case Ket.Egress.request("GET", s.url, headers, "", egress) do
      {:ok, %{status: 304}} ->
        {:ok, %{"skipped" => "not modified"}, %{}}

      {:ok, %{status: st, body: body} = r} when st in 200..299 ->
        sha = :crypto.hash(:sha256, body) |> Base.encode16(case: :lower)

        cursor =
          Map.merge(cur, %{
            "etag" => header(r, "etag"),
            "last_modified" => header(r, "last-modified"),
            "sha256" => sha
          })

        if sha == cur["sha256"],
          do: {:ok, %{"skipped" => "unchanged"}, %{source_cursor: cursor}},
          else: import_sheet(s, body, cursor)

      {:ok, %{status: st}} ->
        {:error, "the sheet URL answered HTTP #{st}", %{}}

      {:error, reason} ->
        {:error, "the sheet URL failed: #{inspect(reason)}", %{}}
    end
  end

  defp import_sheet(s, body, cursor) do
    case Files.read(body, s.column_map || %{}) do
      {:ok, rows, bad} ->
        with {:ok, n} <- write(s, rows, :dates) do
          AdSpend.touch(s, Enum.map(rows, &%{date: &1["date"]}))

          {:ok,
           %{
             "rows_read" => length(rows) + length(bad),
             "written" => n,
             "rejected" => length(bad)
           }, %{source_cursor: cursor}}
        end

      {:error, msg} ->
        {:error, msg, %{}}
    end
  end

  defp allow, do: [allow_hosts: Application.get_env(:ket, AdSpend, [])[:allow_hosts] || []]

  defp header(%{headers: h}, name) do
    case List.keyfind(h, name, 0) do
      {_, v} -> v
      nil -> nil
    end
  end

  # --- script -------------------------------------------------------------------------------------------------------

  @doc """
  Runs a script source's job now: the env's `schedules.cron:<job>` schedule of the script named `script` (its
  path or `scr_` id). Records a `sync` run with the job id.
  """
  @spec run_script(Source.t(), String.t()) :: {:ok, Run.t()} | {:error, Error.t()}
  def run_script(s, created_by) do
    case schedule(s) do
      nil ->
        {:error,
         Error.new(
           :not_found,
           "no cron job #{inspect(s.job)} of script #{inspect(s.script)} in this environment",
           %{
             reason: "no_schedule"
           }
         )}

      row ->
        with {:ok, %{job_id: job}} <- Schedules.run_now(s.env_id, row.script_id, row.name) do
          run =
            AdSpend.record_run(
              s,
              "sync",
              "ok",
              %{"script" => s.script, "job" => s.job},
              %{"job_id" => job},
              nil,
              created_by
            )

          {:ok, run}
        end
    end
  end

  defp schedule(s) do
    Repo.one(
      from(x in Schedules.Schedule,
        where:
          x.env_id == ^s.env_id and x.name == ^s.job and
            (x.script == ^s.script or x.script_id == ^s.script),
        limit: 1
      )
    )
  end

  # --- results ------------------------------------------------------------------------------------------------------

  defp record({:ok, stats, extra}, run, s) do
    finish(run, "ok", stats, nil)

    if c = extra[:source_cursor],
      do: Repo.update_all(from(x in Source, where: x.id == ^s.id), set: [cursor: c])
  end

  defp record({:error, msg, stats}, run, s) do
    finish(run, "error", stats, msg)
    failed(Repo.get(Source, s.id) || s, msg, run)
  end

  defp finish(run, status, stats, error) do
    Repo.update_all(from(r in Run, where: r.id == ^run.id and r.status == "running"),
      set: [
        status: status,
        stats: stats,
        error: error && String.slice(error, 0, 500),
        finished_at: DateTime.utc_now()
      ]
    )
  end

  defp failed(s, msg, run) do
    failures = s.failures + 1
    status = if failures >= @fail_after, do: "failing", else: s.status

    s
    |> Ecto.Changeset.change(
      failures: failures,
      status: status,
      last_error: String.slice(msg, 0, 500),
      last_sync_at: DateTime.utc_now()
    )
    |> Repo.update!()

    Webhooks.enqueue(
      "ad_spend.sync_failed",
      s.env_id,
      AdSpend.system(),
      %{
        source_id: s.id,
        name: s.name,
        platform: s.platform,
        run_id: run.id,
        kind: run.kind,
        failures: failures,
        status: status,
        error: String.slice(msg, 0, 500)
      },
      dedupe: "ad_spend.sync_failed:#{s.id}:#{Date.utc_today()}"
    )
  end

  defp iso(d), do: Date.to_iso8601(d)
end
