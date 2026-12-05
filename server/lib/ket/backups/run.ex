defmodule Ket.Backups.Run do
  @moduledoc """
  One backup run (13 §3, §4): holds object GC, freezes analytics writes, opens the app-DB snapshot (the cut,
  `cutAt`), streams the sections into one `.ketbak` file (`Ket.Backups.Format.write/3`: app DB in foreign-key order,
  analytics base then finalized rollups, objects, config, keyring, manifest) and records the result in the catalog
  row. The freeze ends right after the analytics section (or early, at 50 % WAL, marking the run `fuzzy`), the GC
  hold when the file is complete; both also on failure.

  Writes into the app DB never happen inside the Postgres snapshot transaction (it is read-only): the catalog row is
  updated before and after it, and the freeze is lifted from a separate process.
  """

  alias Ket.Analytics.{Freeze, Migrate}
  alias Ket.Backups.{Backup, Format}
  alias Ket.Backups.Sources.{Analytics, AppDB, Objects}

  # the GC hold doubles as the run's heartbeat (`Ket.Backups.reap/0` fails a run whose hold went stale)
  @beat_ms 60_000
  @fuzzy_fill 0.5

  @doc """
  Runs the backup of catalog row `id` with `spec` (`Ket.Backups.normalize/1`; `passphrase` in it when a passphrase
  recipient is asked). Options (tests): `:staging_dir`, `:after_cut` (called with the snapshot after the cut),
  `:wal_fill` (0-arity, 0.0..1.0), `:analytics` (a `Ket.Analytics.Migrate` source side; default the node's pools),
  `:native_target` / `:native_exec` (native analytics, #252). Returns the updated row.
  """
  @spec run(String.t(), map, keyword) :: {:ok, Backup.t()} | {:error, Ket.Error.t()}
  def run(id, spec, opts \\ []) do
    row = Ket.Repo.get!(Backup, id)
    {:ok, state} = Agent.start_link(fn -> initial() end)

    result =
      with {:ok, file} <- target_file(row, spec, opts) do
        Ket.Storage.hold_gc(id)
        beat = spawn_link(fn -> beat(id) end)

        try do
          write(row, spec, file, state, opts)
        rescue
          e -> {:error, Ket.Error.new(:unavailable, "backup failed: " <> Exception.message(e))}
        after
          Process.unlink(beat)
          Process.exit(beat, :kill)
          release_freeze(state, nil)
          Ket.Storage.release_gc(id)
        end
      end

    finish(row, result, state)
  end

  defp beat(id) do
    receive do
    after
      @beat_ms ->
        try do
          Ket.Storage.touch_gc(id)
        rescue
          _ -> :ok
        catch
          :exit, _ -> :ok
        end
    end

    beat(id)
  end

  defp initial,
    do: %{
      counts: %{},
      tables: %{},
      objects: 0,
      bytes: 0,
      missing: [],
      warnings: [],
      consistency: "strict",
      reason: nil,
      frozen_by_run: false,
      read_only: false,
      native: nil
    }

  # --- destination ------------------------------------------------------------------------------------------------

  # the destination directory is the operator's (staging dir or a local path an instance admin chose)
  # sobelow_skip ["Traversal.FileModule"]
  defp target_file(row, _spec, opts) do
    dir =
      case row.destination do
        %{"kind" => "local", "path" => path} -> path
        _ -> Ket.Backups.staging_dir(opts)
      end

    case File.mkdir_p(dir) do
      :ok ->
        {:ok, Path.join(dir, row.id <> ".ketbak")}

      {:error, reason} ->
        {:error,
         Ket.Error.new(:unavailable, "cannot create #{dir}: #{:file.format_error(reason)}")}
    end
  end

  # --- the run ----------------------------------------------------------------------------------------------------

  defp write(row, spec, file, state, opts) do
    mode = get_in(spec, ["include", "analytics"]) || "logical"
    analytics? = mode != "skip" and analytics_running?(opts)
    if analytics?, do: freeze(row.id, state)

    opts =
      opts
      |> Keyword.put_new(:staging_dir, Ket.Backups.staging_dir(opts))
      |> Keyword.put(:id, row.id)

    run = %{
      row: row,
      spec: spec,
      file: file,
      state: state,
      opts: opts,
      mode: mode,
      analytics?: analytics?
    }

    AppDB.with_snapshot(opts, &in_snapshot(run, &1))
  end

  defp in_snapshot(run, snap) do
    # a Postgres snapshot transaction is read-only (a sandboxed test transaction is not)
    read_only = snap.kind == :postgres and snap.snapshot_id != nil

    # a Turso retry runs this again: counts start over; a fuzzy run (freeze not taken) stays fuzzy
    Agent.update(run.state, fn s ->
      {consistency, reason} =
        if s.consistency == "fuzzy",
          do: {s.consistency, s.reason},
          else: {snap.consistency, snap.reason}

      %{
        s
        | counts: %{},
          tables: %{},
          objects: 0,
          bytes: 0,
          missing: [],
          native: nil,
          consistency: consistency,
          reason: reason,
          read_only: read_only
      }
    end)

    scope = scope(run.row)

    with {:ok, sets, env_ids} <- AppDB.scope_sets(snap, raw_scope(scope)),
         {:ok, specs} <- AppDB.plan(snap, scope.kind),
         {:ok, native} <- native(run.mode, scope, run.opts, run.row.id) do
      Agent.update(run.state, &%{&1 | native: native})
      # the backend's own snapshot is taken: analytics writes may resume
      if native, do: release_freeze(run.state, nil)

      ctx = %{
        snap: snap,
        scope: scope,
        sets: sets,
        env_ids: env_ids,
        specs: specs,
        native: native
      }

      write_file(run, ctx)
    end
  end

  defp write_file(%{state: state, spec: spec} = run, ctx) do
    version = AppDB.schema_version(ctx.snap)

    actx = %{
      snap: ctx.snap,
      sets: ctx.sets,
      scope_kind: ctx.scope.kind,
      version: version,
      specs: ctx.specs
    }

    {keys, missing} = object_keys(spec, ctx)
    Agent.update(state, &%{&1 | missing: missing})

    entries =
      [
        Stream.map(AppDB.entries(actx), &(&1 |> counted(state) |> guarded(run))),
        Stream.map(Analytics.entries(analytics_ctx(run, ctx)), &counted(&1, state)),
        keys
        |> Objects.entries(&missing(state, &1), &bytes(state, &1))
        |> Stream.each(fn _ -> Agent.update(state, &%{&1 | objects: &1.objects + 1}) end)
        |> Stream.map(&guarded(&1, run)),
        if(ctx.scope.kind == :instance, do: [Objects.config_entry()], else: []),
        if(spec["include"]["keyring"], do: [Objects.keyring_entry()], else: [])
      ]
      |> Stream.concat()

    Format.write(run.file, entries,
      backup_id: run.row.id,
      compression: compression(spec["compression"]),
      recipients: recipients(spec),
      header: fn -> header(ctx, version, run.mode, spec, state) end,
      manifest: fn -> manifest(ctx, state) end
    )
    |> then(&with({:ok, header} <- &1, do: {:ok, header, ctx.snap}))
  end

  defp object_keys(spec, ctx) do
    if Map.get(spec["include"] || %{}, "objects", true) do
      columns = Map.new(ctx.specs, fn s -> {s.name, Enum.map(s.columns, &elem(&1, 0))} end)
      Objects.keys(%{snap: ctx.snap, sets: ctx.sets, scope: ctx.scope, columns: columns})
    else
      {[], []}
    end
  end

  defp analytics_ctx(run, ctx) do
    %{
      side: run.opts[:analytics] || node_side(),
      env_ids: ctx.env_ids,
      mode: if(run.analytics? and ctx.native == nil, do: run.mode, else: "skip"),
      release: &release_freeze(run.state, &1),
      wal_fill: run.opts[:wal_fill] || (&Analytics.wal_fill/0)
    }
  end

  # the 50 % WAL guard of the analytics read (13 §4 step 3) for the other sections read under the freeze
  defp guarded(entry, run),
    do: %{entry | data: Stream.each(entry.data, fn _ -> wal_guard(run) end)}

  defp wal_guard(%{state: state, opts: opts}) do
    fill = opts[:wal_fill] || (&Analytics.wal_fill/0)

    if Agent.get(state, & &1.frozen_by_run) and fill.() >= @fuzzy_fill,
      do:
        release_freeze(
          state,
          "the write-ahead log reached 50 % of KET_WAL_MAX_BYTES during the backup"
        )
  end

  # the node's own pools, its boot config naming the database
  defp node_side,
    do: Migrate.side(Ket.Analytics.name(), :read, Application.get_env(:ket, :boot, []))

  defp analytics_running?(opts), do: opts[:analytics] != nil or Ket.Analytics.running?()

  defp freeze(id, state) do
    unless Freeze.frozen?() do
      # {:error, :busy}: an insert in flight did not finish in time; it lands before or after the cut
      case Freeze.freeze("backup:" <> id) do
        {:error, reason} when reason != :busy ->
          warn(state, "analytics writes could not be frozen: #{inspect(reason)}")
          fuzzy(state, "analytics writes were not frozen")

        _ ->
          Agent.update(state, &%{&1 | frozen_by_run: true})
      end
    end
  end

  # lifts the run's own freeze once; `reason` (not nil): early, the run becomes fuzzy. From a separate process
  # while this one is inside the read-only Postgres snapshot transaction.
  defp release_freeze(state, reason) do
    if Process.alive?(state) and Agent.get(state, & &1.frozen_by_run) do
      Agent.update(state, &%{&1 | frozen_by_run: false})
      unfreeze = fn -> Freeze.unfreeze("backup") end

      if Agent.get(state, & &1.read_only),
        do: Task.await(Task.async(unfreeze), 30_000),
        else: unfreeze.()

      if reason, do: fuzzy(state, reason)
    end

    :ok
  end

  defp fuzzy(state, reason),
    do: Agent.update(state, &%{&1 | consistency: "fuzzy", reason: reason})

  defp warn(state, text), do: Agent.update(state, &%{&1 | warnings: &1.warnings ++ [text]})
  defp missing(state, key), do: Agent.update(state, &%{&1 | missing: &1.missing ++ [key]})
  defp bytes(state, n), do: Agent.update(state, &%{&1 | bytes: &1.bytes + n})

  # per source: tables and rows, read from each entry's end
  defp counted(entry, state) do
    source = entry.begin.source
    meta = entry.end_meta

    %{
      entry
      | end_meta: fn ->
          r = meta.()

          Agent.update(state, fn s ->
            {t, n} = Map.get(s.counts, source, {0, 0})

            %{
              s
              | counts: Map.put(s.counts, source, {t + 1, n + r.rows}),
                tables: Map.put(s.tables, entry.begin.path, r.rows)
            }
          end)

          r
        end
    }
  end

  defp native("native", %{kind: :instance}, opts, id) do
    side = opts[:analytics] || node_side()

    cond do
      side.kind not in [:clickhouse, :doris] ->
        {:error,
         Ket.Error.new(
           :invalid_input,
           "native analytics backups exist for ClickHouse and Doris only"
         )}

      opts[:native_target] == nil ->
        {:error,
         Ket.Error.new(
           :invalid_input,
           "native analytics backups need an S3-compatible destination"
         )}

      true ->
        Analytics.native(side, opts[:native_target], id, opts[:native_exec])
    end
  end

  defp native("native", _scope, _opts, _id),
    do:
      {:error, Ket.Error.new(:invalid_input, "native analytics backups are instance-scope only")}

  defp native(_mode, _scope, _opts, _id), do: {:ok, nil}

  defp compression(%{"algo" => "none"}), do: :none

  defp compression(%{"algo" => algo, "level" => level}),
    do: {String.to_existing_atom(algo), level}

  defp compression(_), do: {:zstd, 3}

  defp recipients(spec) do
    pw = spec["passphrase"]

    case spec["encryption"] do
      "none" -> []
      "passphrase" -> [{:passphrase, pw}]
      "keyring+passphrase" -> [:keyring, {:passphrase, pw}]
      _ -> [:keyring]
    end
  end

  # --- header, manifest, catalog ----------------------------------------------------------------------------------

  defp scope(row) do
    %{
      kind: String.to_existing_atom(row.scope),
      org_id: row.org_id,
      project_id: row.project_id,
      env_id: row.env_id
    }
  end

  defp raw_scope(scope) do
    Map.new(scope, fn
      {:kind, k} -> {:kind, k}
      {k, nil} -> {k, nil}
      {k, id} -> {k, id |> Ket.ID.decode() |> elem(1) |> elem(1)}
    end)
  end

  defp header(%{scope: scope, snap: snap, native: native}, version, mode, spec, state) do
    s = Agent.get(state, & &1)
    {app_tables, app_rows} = Map.get(s.counts, "app_db", {0, 0})
    {an_tables, an_rows} = Map.get(s.counts, "analytics", {0, 0})

    %{
      scope:
        %{
          kind: to_string(scope.kind),
          orgId: scope.org_id,
          projectId: scope.project_id,
          envId: scope.env_id
        }
        |> Map.reject(fn {_, v} -> v == nil end),
      schema: %{
        appDbKind: to_string(snap.kind),
        appDb: version && to_string(version),
        analyticsKind: to_string(Ket.Analytics.name()),
        analytics: Ket.Analytics.schema_version()
      },
      contents: %{
        appDb: %{tables: app_tables, rows: app_rows},
        analytics:
          %{mode: if(native, do: "native", else: mode), tables: an_tables, rows: an_rows}
          |> then(&if native, do: Map.merge(&1, %{hashed: false, encrypted: false}), else: &1),
        git: %{
          repos: Map.get(s.tables, "app_db/git_repos", 0),
          objects: Map.get(s.tables, "app_db/git_objects", 0)
        },
        objects: %{count: s.objects, bytes: s.bytes, missing: length(s.missing)},
        keyring: spec["include"]["keyring"] == true,
        requestTraces: spec["include"]["request_traces"] == true
      },
      cutAt: iso(snap.cut_at),
      consistency: s.consistency
    }
  end

  defp manifest(%{scope: scope, snap: snap, env_ids: env_ids, native: native}, state) do
    s = Agent.get(state, & &1)

    %{
      cutAt: iso(snap.cut_at),
      consistency: s.consistency,
      consistencyReason: s.reason,
      snapshotId: snap.snapshot_id,
      scope: to_string(scope.kind),
      envs: if(env_ids == :all, do: "all", else: Enum.map(env_ids, &Ket.ID.encode("env", &1))),
      missing: s.missing,
      warnings: s.warnings,
      analytics: native && %{native: native}
    }
  end

  defp finish(row, result, state) do
    s = if Process.alive?(state), do: Agent.get(state, & &1), else: initial()
    if Process.alive?(state), do: Agent.stop(state)
    now = DateTime.utc_now()

    changes =
      case result do
        {:ok, header, snap} ->
          %{
            status: if(s.missing == [] and s.warnings == [], do: "ok", else: "ok_with_warnings"),
            location: location(row, header),
            processed_bytes: header["processedSize"],
            raw_bytes: header["rawSize"],
            processed_sha256: sha(header["processedHash"]),
            raw_sha256: sha(header["rawHash"]),
            header: Format.public_header(header),
            consistency: header["consistency"],
            cut_at: snap.cut_at,
            finished_at: now
          }

        {:error, %Ket.Error{message: message}} ->
          %{status: "failed", error: message, finished_at: now}
      end

    updated = row |> Ecto.Changeset.change(changes) |> Ket.Repo.update!()

    case result do
      {:ok, _, _} -> {:ok, updated}
      {:error, _} = e -> e
    end
  end

  defp location(row, _header) do
    case row.destination do
      %{"kind" => "local", "path" => path} -> Path.join(path, row.id <> ".ketbak")
      _ -> row.id <> ".ketbak"
    end
  end

  defp sha("sha256:" <> hex), do: Base.decode16!(hex, case: :lower)
  defp sha(_), do: nil

  defp iso(dt), do: dt |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601()
end
