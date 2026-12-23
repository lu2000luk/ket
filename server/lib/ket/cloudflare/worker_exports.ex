defmodule Ket.Cloudflare.WorkerExports do
  @moduledoc """
  The export of workers, turned on and off through Cloudflare's script settings API (28 §8.4, §3.4): `list/2`,
  `enable/3`, `disable/3`, and what keeps it true afterwards.

  A worker's destinations of other services stay, and so does everything else in its `observability` block; what was
  there before is kept in `cloudflare_worker_exports` and comes back when Ket's names leave. `wrangler deploy` writes
  the block of the worker's config file over these settings, or turns observability off when the file has none, so
  each result carries the lines to commit, and `recheck/1` (with the install's health check, every five minutes) sees
  a deploy that removed the export.

  Cloudflare marks `/script-settings` deprecated in favour of `PATCH /accounts/{id}/workers/workers/{name}`, which takes
  the same `observability` object: `read/3` and `write/4` are the only places to change.

  https://developers.cloudflare.com/api/resources/workers/subresources/scripts/subresources/script_and_version_settings/
  https://developers.cloudflare.com/changelog/post/2025-11-21-wrangler-deploy-remote-config-management/
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.Cloudflare.{Api, Destinations, Observability, WorkerExport}
  alias Ket.{Error, Repo}
  alias Ket.Integrations.Integration

  @signals Observability.signals()

  # --- list ---------------------------------------------------------------------------------------------------------

  @doc """
  The workers of the install's accounts with their export: those Ket turned on that are gone at Cloudflare included.
  `opts`: `account_id`, `q` (part of the name), `state`, `limit`, `after`. `{:ok, {rows, next}}`.
  """
  @spec list(Integration.t(), keyword()) ::
          {:ok, {[map()], String.t() | nil}} | {:error, Error.t()}
  def list(install, opts \\ []) do
    with {:ok, rows} <- all(install, opts[:account_id]) do
      rows
      |> Enum.filter(&wanted?(&1, opts))
      |> Repo.Page.list(&key/1, opts[:limit], opts[:after])
    end
  end

  @doc "Every row of `list/2`, of one account or of all."
  @spec all(Integration.t(), String.t() | nil) :: {:ok, [map()]} | {:error, Error.t()}
  def all(install, account_id \\ nil) do
    with {:ok, api} <- Api.open(install),
         {:ok, accounts} <- accounts(api, account_id),
         do: workers(api, accounts)
  end

  defp key(w), do: "#{w.script}/#{w.account_id}"

  defp wanted?(w, opts) do
    q = String.downcase(opts[:q] || "")
    String.contains?(String.downcase(w.script), q) and opts[:state] in [nil, w.state]
  end

  defp accounts(api, nil), do: {:ok, api.accounts}
  defp accounts(api, id), do: with({:ok, id} <- Api.account(api, id), do: {:ok, [id]})

  defp workers(api, accounts) do
    ours = own_names(api.install_id)

    Enum.reduce_while(accounts, {:ok, []}, fn account, {:ok, acc} ->
      case scripts(api, account) do
        {:ok, scripts} -> {:cont, {:ok, acc ++ views(api, account, scripts, ours[account] || [])}}
        error -> {:halt, error}
      end
    end)
  end

  defp views(api, account, scripts, ours) do
    rows = Map.new(rows(api.install_id, account), &{&1.script, &1})
    live = for %{"id" => id} = s <- scripts, do: view(account, id, s, rows[id], ours)
    gone = Map.drop(rows, Enum.map(scripts, & &1["id"]))
    live ++ for {id, row} <- gone, do: view(account, id, %{}, %{row | state: :gone}, ours)
  end

  defp view(account, name, script, row, ours) do
    block = Observability.normal(script["observability"])
    state = state(block, row, ours)
    fix = if state == "removed", do: Observability.again(block, row.destinations, row.written)
    last = row || %WorkerExport{}

    %{
      script: name,
      account_id: account,
      state: state,
      managed: row != nil,
      removed_at: if(state == "removed", do: last.removed_at),
      deployed_at: script["modified_on"] || last.deployed_at,
      deployed_from: script["last_deployed_from"] || last.deployed_from,
      traces: section(block["traces"], ours),
      logs: section(block["logs"], ours),
      diff_toml: fix && Observability.diff(Observability.toml(block), Observability.toml(fix)),
      diff_jsonc: fix && Observability.diff(Observability.jsonc(block), Observability.jsonc(fix))
    }
  end

  defp state(_block, %{state: :gone}, _ours), do: "gone"

  defp state(block, %{destinations: names}, _ours),
    do: if(missing(block, names) == [], do: "exporting", else: "removed")

  # one that names a destination of ours by its own config counts too
  defp state(block, nil, ours) do
    on? =
      &(block[&1]["enabled"] == true and
          block[&1]["destinations"] -- ours != block[&1]["destinations"])

    if Enum.any?(@signals, on?), do: "exporting", else: "off"
  end

  defp section(s, ours) do
    others = s["destinations"] -- ours

    %{
      enabled: s["enabled"] == true,
      destinations: s["destinations"] -- others,
      other_destinations: others,
      head_sampling_rate: s["head_sampling_rate"],
      persist: s["persist"]
    }
  end

  # account => the names of the install's destinations there
  defp own_names(install_id) do
    install_id
    |> Destinations.of_install()
    |> Enum.filter(&(&1.mode == :api))
    |> Enum.group_by(& &1.account_id, & &1.name)
  end

  defp missing(block, destinations),
    do:
      for(
        {signal, [_ | _] = names} <- destinations,
        not Observability.exports?(block, signal, names),
        do: signal
      )

  # --- enable, disable ----------------------------------------------------------------------------------------------

  @doc """
  Turns the export of `attrs.scripts` on. `attrs`: `scripts`, `account_id`, `env_id` (whose destinations; default the
  install's, or the only env that has some), `destinations` (ids; default all of the install in that env),
  `head_sampling_rate`, `persist`, `invocation_logs`, `propagation_policy`, `dry_run`. One result per worker,
  `{:ok, results}`; the first error when none worked.
  """
  @spec enable(Integration.t(), map()) :: {:ok, [map()]} | {:error, Error.t()}
  def enable(install, attrs) do
    with {:ok, api} <- Api.open(install),
         {:ok, account} <- Api.account(api, attrs[:account_id]),
         {:ok, names} <- chosen(install, account, attrs),
         do: each(api, attrs.scripts, account, &wire(api, account, &1, names, attrs))
  end

  defp wire(api, account, worker, names, attrs) do
    row = row(api.install_id, account, worker)

    with {:ok, block} <- read(api, account, worker) do
      base = if row, do: Observability.again(block, row.destinations, row.written), else: block
      new = Observability.enable(base, names, attrs)

      if attrs[:dry_run] == true,
        do: {:ok, block, new, nil},
        else: turn_on(api, account, worker, row, {block, new}, names)
    end
  end

  # the row is there before the call: whatever becomes of the answer, `before` is known and remove finds the worker
  defp turn_on(api, account, worker, row, {block, new}, names) do
    kept = keep(api, account, worker, row, block, new, names)

    case change(api, account, worker, block, new, %{}) do
      {:ok, _, written, _} = done ->
        put(kept, %{written: written})
        done

      {:error, e} ->
        # shortcut: while it is not known, `written` is the wanted block; enable again before disable if options changed
        if not Api.unsure?(e), do: take_back(kept, row)
        {:error, e}
    end
  end

  defp take_back(kept, nil), do: Repo.delete(kept, stale_error_field: :id)

  defp take_back(kept, row),
    do:
      put(
        kept,
        Map.take(row, [:destinations, :before, :written, :state, :removed_at, :checked_at])
      )

  # deleted meanwhile with its install: nothing to keep
  defp put(row, changes),
    do: row |> Ecto.Changeset.change(changes) |> Repo.update(stale_error_field: :id)

  # signal => names
  defp chosen(install, account, attrs) do
    all =
      for d <- Destinations.of_install(install.id),
          d.account_id == account,
          d.mode == :api,
          d.cloudflare_ref != nil,
          do: d

    with {:ok, picked} <-
           pick(all, attrs[:destinations], attrs[:env_id] || install.config["env_id"], account),
         do: {:ok, Enum.group_by(picked, &to_string(&1.signal), & &1.name)}
  end

  defp pick(all, ids, _env, account) when is_list(ids) do
    case ids -- Enum.map(all, & &1.id) do
      [] ->
        {:ok, Enum.filter(all, &(&1.id in ids))}

      unknown ->
        Api.invalid(
          "unknown_destination",
          "#{Enum.join(unknown, ", ")}: not a destination this connection manages in account #{account}. " <>
            "cloudflare.status lists them."
        )
    end
  end

  defp pick(all, nil, env, _account) do
    picked = if env, do: Enum.filter(all, &(&1.env_id == env)), else: all

    case Enum.uniq_by(picked, & &1.env_id) do
      [_] ->
        {:ok, picked}

      [] ->
        Api.invalid(
          "no_destination",
          "There is no destination to export to yet. Create one with cloudflare_destinations.create and this " <>
            "connection as integration, or name the environment (env_id) that has some."
        )

      _ ->
        Api.invalid(
          "environment_needed",
          "This connection has destinations in several environments: say which one with env_id."
        )
    end
  end

  @doc """
  Takes Ket's destinations out of `attrs.scripts` again and restores what was there before. `attrs`: `scripts`,
  `account_id`, `dry_run`; `names` (signal → destination names) takes only those out. Results as `enable/2`.
  """
  @spec disable(Integration.t(), map()) :: {:ok, [map()]} | {:error, Error.t()}
  def disable(install, attrs) do
    with {:ok, api} <- Api.open(install),
         {:ok, account} <- Api.account(api, attrs[:account_id]) do
      ours = own_names(install.id)[account] || []

      each(api, attrs.scripts, account, fn worker ->
        row = row(api.install_id, account, worker)
        # every name of ours, those the worker's own config brought included
        all = Map.new(@signals, &{&1, Enum.uniq(ours ++ ((row && row.destinations[&1]) || []))})
        names = attrs[:names] || all
        unwire(api, account, worker, row, names, attrs)
      end)
    end
  end

  @doc "`disable/2` of every worker Ket turned on, in all accounts; no error when some or all fail."
  @spec disable_all(Integration.t()) :: {:ok, [map()]} | {:error, Error.t()}
  def disable_all(install) do
    with {:ok, api} <- Api.open(install) do
      {:ok,
       for row <- managed(install.id) do
         done =
           Api.locked(api, fn ->
             unwire(api, row.account_id, row.script, row, row.destinations, %{})
           end)

         result({row.script, done}, row.account_id)
       end}
    end
  end

  # each worker on its own, one after the other: a failure leaves the others as they are
  defp each(api, workers, account, fun) do
    results =
      for worker <- Enum.uniq(workers) do
        {worker, Api.locked(api, fn -> fun.(worker) end)}
      end

    case results do
      [{_, {:error, e}} | _] ->
        if Enum.all?(results, &match?({_, {:error, _}}, &1)),
          do: {:error, e},
          else: {:ok, Enum.map(results, &result(&1, account))}

      _ ->
        {:ok, Enum.map(results, &result(&1, account))}
    end
  end

  defp result({worker, {:ok, block, new, req}}, account),
    do: %{
      script: worker,
      account_id: account,
      ok: true,
      changed: block != new,
      error: nil,
      reason: nil,
      request_id: req,
      wrangler_toml: Observability.toml(new),
      wrangler_jsonc: Observability.jsonc(new),
      diff_toml: Observability.diff(Observability.toml(block), Observability.toml(new)),
      diff_jsonc: Observability.diff(Observability.jsonc(block), Observability.jsonc(new))
    }

  defp result({worker, {:error, e}}, account),
    do: %{
      script: worker,
      account_id: account,
      ok: false,
      changed: false,
      error: e.message,
      reason: to_string(e.details[:reason] || e.code),
      request_id: nil,
      wrangler_toml: nil,
      wrangler_jsonc: nil,
      diff_toml: nil,
      diff_jsonc: nil
    }

  # `{:ok, block before, block after, request id}`; the caller holds the lock
  defp change(api, account, worker, block, new, attrs) do
    if attrs[:dry_run] == true or new == block do
      {:ok, block, new, nil}
    else
      with {:ok, written, req} <- write(api, account, worker, block, new),
           do: {:ok, block, written, req}
    end
  end

  defp keep(api, account, worker, row, block, written, names) do
    had = if row, do: row.destinations, else: %{}
    all = Map.new(@signals, &{&1, Enum.uniq((had[&1] || []) ++ (names[&1] || []))})
    # names that were there before Ket came are Ket's now too
    before =
      Observability.rebase(
        row && row.before,
        Observability.without(block, minus(names, had)),
        had
      )

    changes =
      (row || %WorkerExport{integration_id: api.install_id, account_id: account, script: worker})
      |> Ecto.Changeset.change(%{
        destinations: all,
        before: before,
        written: written,
        state: :exporting,
        removed_at: nil,
        checked_at: DateTime.utc_now()
      })

    {:ok, kept} = Repo.insert_or_update(changes)
    kept
  end

  defp minus(names, had), do: Map.new(names, fn {s, list} -> {s, list -- (had[s] || [])} end)

  # takes `names` out of a worker and off its row
  defp unwire(api, account, worker, row, names, attrs) do
    write? = row != nil and attrs[:dry_run] != true
    row = row || %WorkerExport{destinations: %{}}
    left = Map.new(@signals, &{&1, (row.destinations[&1] || []) -- (names[&1] || [])})
    last = for {signal, []} <- left, do: signal

    with {:ok, block} <- read(api, account, worker),
         # only the signals that have one: the others are not ours to touch
         names = present(names, block),
         new = Observability.disable(block, names, row.before, {row.written, last}),
         {:ok, block, new, req} <- change(api, account, worker, block, new, attrs) do
      if write?, do: shrink(row, left, new)
      {:ok, block, new, req}
    else
      {:error, e} -> if write? and Api.gone?(e), do: forget(row), else: {:error, e}
    end
  end

  defp present(names, block),
    do: Map.new(names, fn {s, list} -> {s, list -- (list -- block[s]["destinations"])} end)

  # the worker was deleted: nothing left to undo
  defp forget(row) do
    Repo.delete(row, stale_error_field: :id)
    {:ok, %{}, %{}, nil}
  end

  defp shrink(row, left, written) do
    if Enum.all?(left, fn {_, names} -> names == [] end) do
      Repo.delete(row, stale_error_field: :id)
    else
      row |> Ecto.Changeset.change(%{destinations: left, written: written}) |> Repo.update!()
    end
  end

  @doc "Takes destination `d` out of every worker Ket turned on (before it is deleted): `{:ok, request ids}`. Needs the lock."
  @spec drop(Api.t(), map()) :: {:ok, [String.t()]} | {:error, Error.t()}
  def drop(api, d) do
    signal = to_string(d.signal)

    for(
      row <- rows(api.install_id, d.account_id),
      d.name in (row.destinations[signal] || []),
      do: row
    )
    |> Enum.reduce_while({:ok, []}, fn row, {:ok, reqs} ->
      case unwire(api, row.account_id, row.script, row, %{signal => [d.name]}, %{}) do
        {:ok, _, _, req} ->
          {:cont, {:ok, [req | reqs]}}

        {:error, e} ->
          {:halt,
           {:error,
            %{
              e
              | message:
                  "#{d.name} was not deleted: Ket could not take it out of the Worker #{row.script}. #{e.message}"
            }}}
      end
    end)
  end

  @doc "The workers Ket turned on for an install."
  @spec managed(String.t()) :: [WorkerExport.t()]
  def managed(install_id),
    do:
      Repo.all(
        from(w in WorkerExport,
          where: w.integration_id == ^install_id,
          order_by: [w.script, w.id]
        )
      )

  # --- after a deploy -----------------------------------------------------------------------------------------------

  @doc """
  Whether each worker Ket turned on still exports (one read per account, one more for each that seems not to):
  updates the rows and says what is wrong, in words.
  """
  @spec recheck(Api.t()) :: [String.t()]
  def recheck(api) do
    api.install_id
    |> managed()
    |> Enum.group_by(& &1.account_id)
    |> Enum.flat_map(fn {account, rows} ->
      case scripts(api, account) do
        {:ok, scripts} ->
          scripts = Map.new(scripts, &{&1["id"], &1})
          Enum.flat_map(rows, &check(api, &1, scripts[&1.script]))

        # says nothing new about the workers: what was wrong still is
        {:error, _} ->
          Enum.flat_map(rows, &known/1)
      end
    end)
  end

  defp check(api, row, script) do
    listed = Observability.normal(script && script["observability"])

    state =
      if script && missing(listed, row.destinations) == [],
        do: :exporting,
        else: Api.locked(api, fn -> confirm(api, row) end)

    case state do
      :exporting ->
        mark(row, script, %{state: :exporting, removed_at: nil})
        []

      {:removed, block, row} ->
        mark(row, script, %{
          state: :removed,
          removed_at: row.removed_at || DateTime.utc_now(),
          before: Observability.rebase(row.before, block, row.destinations)
        })

        known(%{row | state: :removed})

      :gone ->
        mark(row, script, %{state: :gone, removed_at: nil})
        []

      {:unknown, row} ->
        known(row)
    end
  end

  defp known(%{state: :removed} = row),
    do: [
      "Export of #{row.script} removed by a deploy. cloudflare_workers.list shows the lines its Wrangler config needs."
    ]

  defp known(_row), do: []

  # the list may be older than a change Ket just made: the worker's own settings decide
  defp confirm(api, row) do
    with %WorkerExport{} = row <- Repo.get(WorkerExport, row.id),
         {:row, _, {:ok, block}} <- {:row, row, read(api, row.account_id, row.script)} do
      if missing(block, row.destinations) == [], do: :exporting, else: {:removed, block, row}
    else
      nil -> {:unknown, nil}
      {:row, row, {:error, e}} -> if Api.gone?(e), do: :gone, else: {:unknown, row}
    end
  end

  defp mark(row, script, changes) do
    seen = %{
      checked_at: DateTime.utc_now(),
      deployed_at: (script && script["modified_on"]) || row.deployed_at,
      deployed_from: (script && script["last_deployed_from"]) || row.deployed_from
    }

    row |> Ecto.Changeset.change(Map.merge(seen, changes)) |> Repo.update(stale_error_field: :id)
  end

  @doc "destination name => the workers a deploy took it out of, for the installs `ids`: `%{{install, account, name} => [worker]}`."
  @spec removed([String.t()]) :: map()
  def removed([]), do: %{}

  def removed(ids) do
    rows =
      Repo.all(
        from(w in WorkerExport,
          where: w.integration_id in ^ids and w.state == :removed,
          order_by: w.script
        )
      )

    for row <- rows, {_, names} <- row.destinations, name <- names do
      {{row.integration_id, row.account_id, name}, row.script}
    end
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  # --- Cloudflare ---------------------------------------------------------------------------------------------------

  defp rows(install_id, account),
    do:
      Repo.all(
        from(w in WorkerExport,
          where: w.integration_id == ^install_id and w.account_id == ^account
        )
      )

  defp row(install_id, account, worker),
    do: Repo.get_by(WorkerExport, integration_id: install_id, account_id: account, script: worker)

  # the endpoint has no pages
  defp scripts(api, account) do
    with {:ok, rows, _} <-
           Api.request(api, "GET", ["accounts", account, "workers", "scripts"], :scripts_read),
         do: {:ok, List.wrap(rows)}
  end

  defp read(api, account, worker) do
    case Api.request(api, "GET", path(account, worker), :scripts_read) do
      {:ok, r, _} -> {:ok, Observability.normal(r["observability"])}
      {:error, e} -> {:error, no_worker(e, account, worker)}
    end
  end

  # `new` over `old`: the block Cloudflare says it has now
  defp write(api, account, worker, old, new) do
    case Api.request(api, "PATCH", path(account, worker), :scripts_write,
           json: %{observability: new}
         ) do
      {:ok, r, meta} -> {:ok, Observability.normal(r["observability"] || new), meta.request_id}
      {:error, e} -> written(api, account, worker, {old, new}, no_worker(e, account, worker))
    end
  end

  # no answer: the settings say if it was done
  defp written(api, account, worker, {old, new}, e) do
    with true <- Api.unsure?(e),
         {:ok, now} <- read(api, account, worker) do
      cond do
        now == old -> {:error, %{e | details: %{reason: "not_changed"}}}
        has?(now, new) -> {:ok, now, nil}
        true -> {:error, open(e)}
      end
    else
      false -> {:error, e}
      {:error, _} -> {:error, open(e)}
    end
  end

  # Cloudflare may add settings of its own
  defp has?(now, new),
    do: Enum.all?(@signals, &(Map.take(now[&1], Map.keys(new[&1])) == new[&1]))

  defp open(e),
    do: %{
      e
      | message: "#{e.message} Cloudflare may have made the change all the same: try again."
    }

  defp no_worker(e, account, worker) do
    if Api.gone?(e),
      do: %{
        e
        | code: :not_found,
          message:
            "There is no Worker #{worker} in the Cloudflare account #{account}. cloudflare_workers.list shows its workers."
      },
      else: e
  end

  defp path(account, worker),
    do: ["accounts", account, "workers", "scripts", worker, "script-settings"]
end
