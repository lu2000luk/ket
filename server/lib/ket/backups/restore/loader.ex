defmodule Ket.Backups.Restore.Loader do
  @moduledoc """
  The write pass of a restore (13 §8.5): one `Ket.Backups.Format.reduce/4` over the backup, writing each entry as
  it is read: app-DB tables in the file's foreign-key order through the `ket migrate` writer
  (`Ket.Migrate.AppDB.Copy.insert/4`, values converted with `Ket.Migrate.AppDB.Values` from the backup's column
  classes to the target's, so a Postgres backup loads into SQLite and back), analytics base tables through the
  target backend's bulk path (`Ket.Analytics.Migrate.write_rows/5`, tokens `restore:<rst>:<table>:<batch>`, so a
  repeated batch is a no-op), finalized rollups merged into a DuckDB target (`merge_finals/4`; other backends keep
  the rollups their write path rebuilds), objects exactly as stored (`Ket.Storage.put_raw/2`).

  Without `write` (a dry run) nothing is written: the pass counts what the backup holds for the restore scope.

  **Checkpoint.** Every app-DB batch commits together with its row in `ket_migrate_runs` (`run_id = rst_…`, the
  number of batches done as the key), so a killed restore resumes (`resume`): the stream is read again from the
  start, finished tables and committed batches are skipped. Deferred self-references (`Copy.order/1`) are written
  NULL and set once the app DB is in; Postgres sequences are reset.
  """

  alias Ket.Analytics.{Migrate, Schema}
  alias Ket.Backups.Restore.Filter
  alias Ket.Migrate.AppDB.{Conn, Copy, Values}

  @classes Map.new(
             ~w(sqlite uuid bytea json array bool timestamp timestamptz date time numeric float int text)a,
             &{to_string(&1), &1}
           )
  @fixups "#fixups"

  @samples 100

  @doc """
  The initial accumulator of a pass. `ctx`: `%{run, app, tables, deferred, analytics, filter, write, conflict, skip,
  done, staging, stop_after}` (see `Ket.Backups.Restore`); `conflict` maps a table to `:ignore` or `:update`.
  """
  @spec init(map) :: map
  def init(ctx),
    do: %{
      ctx: ctx,
      cur: nil,
      kept: %{},
      backup: %{},
      fixups: [],
      samples: %{},
      specs: %{},
      objects: 0,
      object_bytes: 0,
      warnings: [],
      config: nil,
      keyring: nil,
      manifest: nil,
      batches: 0
    }

  @doc "One read event (`Ket.Backups.Frames`)."
  @spec event(tuple, map) :: map
  def event({:begin, meta}, acc), do: %{acc | cur: begin(meta, acc)}

  def event({:rows, _meta, rows}, %{cur: %{kind: :app}} = acc), do: app_rows(rows, acc)

  def event({:rows, _meta, rows}, %{cur: %{kind: :analytics}} = acc),
    do: analytics_rows(rows, acc)

  def event({:rows, _meta, _rows}, acc), do: acc

  def event({:data, _meta, bin}, %{cur: %{kind: :object, fd: fd}} = acc) when fd != nil do
    :ok = IO.binwrite(fd, bin)
    acc
  end

  def event({:data, _meta, bin}, %{cur: %{kind: kind} = cur} = acc)
      when kind in [:config, :keyring],
      do: %{acc | cur: %{cur | buf: [cur.buf, bin]}}

  def event({:data, _meta, _bin}, acc), do: acc

  def event({:end, meta, end_meta}, acc), do: finish_entry(meta, end_meta, acc)
  def event({:manifest, m}, acc), do: %{acc | manifest: m}
  def event(_event, acc), do: acc

  # --- entries ----------------------------------------------------------------------------------------------------

  defp begin(%{"source" => "app_db", "table" => t, "columns" => cols, "path" => path}, acc) do
    ctx = acc.ctx
    names = Enum.map(cols, & &1["name"])
    target = Map.get(ctx.tables, t)

    base = %{kind: :app, path: path, table: t, names: names, batch: 0, write: false, spec: nil}

    cond do
      target == nil ->
        Map.put(base, :warn, "#{t} is not in this Ket's schema: not restored")

      not ctx.write or t in ctx.skip ->
        base

      true ->
        cp = Map.get(ctx.done, t, %{batches: 0, rows: 0, done: false})
        spec = insert_spec(t, cols, target, Map.get(ctx.deferred, t, []))

        %{
          base
          | write: not cp.done,
            spec: spec
        }
        |> Map.merge(%{done_batches: cp.batches, rows_done: cp.rows, finished: cp.done})
    end
  end

  defp begin(
         %{"source" => "analytics", "table" => t, "columns" => cols, "path" => path} = meta,
         acc
       ) do
    names = Enum.map(cols, & &1["name"])
    form = meta["form"] || "base"
    side = acc.ctx.analytics
    known? = Schema.table(t) != nil

    cur = %{kind: :analytics, path: path, table: t, form: form, names: names, write: false}

    cond do
      not known? ->
        Map.put(cur, :warn, "analytics table #{t} is not in this Ket's schema: not restored")

      skip_analytics?(acc.ctx, side, path) ->
        cur

      form == "finalized" and names != Migrate.final_columns(t) ->
        Map.put(
          cur,
          :warn,
          "#{t}: the backup's rollup columns differ from this Ket's: rebuilt only"
        )

      form == "finalized" ->
        %{cur | write: true}

      true ->
        current = Schema.columns(t)
        cols = Enum.filter(names, &(&1 in current))
        idx = Enum.map(cols, fn c -> Enum.find_index(names, &(&1 == c)) end)
        Map.merge(%{cur | write: true}, %{cols: cols, idx: idx})
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  # a temp file under the node's staging dir, named here; the object key is not part of the path
  defp begin(%{"source" => "objects", "key" => key, "path" => path}, acc) do
    keep? = acc.ctx.filter == nil or Filter.keep_object?(acc.ctx.filter, key)
    cur = %{kind: :object, path: path, key: key, keep: keep?, fd: nil, tmp: nil}

    if keep? and acc.ctx.write and not Map.get(acc.ctx.done, "objects", %{done: false}).done do
      tmp = Path.join(acc.ctx.staging, "restore-obj-#{System.unique_integer([:positive])}")
      File.mkdir_p!(acc.ctx.staging)
      %{cur | fd: File.open!(tmp, [:write, :binary, :raw]), tmp: tmp}
    else
      cur
    end
  end

  defp begin(%{"source" => "config", "path" => path}, _acc),
    do: %{kind: :config, path: path, buf: []}

  defp begin(%{"source" => "keyring", "path" => path}, _acc),
    do: %{kind: :keyring, path: path, buf: []}

  defp begin(%{"path" => path}, _acc), do: %{kind: :other, path: path}

  defp insert_spec(table, cols, target, deferred) do
    to = Map.new(target.columns)

    columns =
      for %{"name" => c, "type" => type} <- cols,
          Map.has_key?(to, c),
          do: {c, Map.get(@classes, type, :text), to[c]}

    names = Enum.map(cols, & &1["name"])

    %{
      name: table,
      columns: columns,
      idx: Enum.map(columns, fn {c, _, _} -> Enum.find_index(names, &(&1 == c)) end),
      defaults: Map.get(target, :defaults, %{}),
      key: target.key,
      deferred: Enum.filter(deferred, &Map.has_key?(to, &1))
    }
  end

  # --- app DB rows --------------------------------------------------------------------------------------------------

  defp app_rows(rows, %{cur: cur, ctx: ctx} = acc) do
    kept =
      if ctx.filter,
        do: Enum.filter(rows, &Filter.keep_row?(ctx.filter, cur.table, cur.names, &1)),
        else: rows

    acc = count(acc, cur.path, length(rows), length(kept))

    if cur.spec && ctx.write do
      converted = Enum.map(kept, &convert(cur.spec, &1))
      acc = collect_fixups(acc, cur.spec, converted)
      write_batch(acc, cur, converted)
    else
      acc
    end
  end

  defp convert(spec, row) do
    Enum.zip_with(spec.columns, spec.idx, fn {_c, from, to}, i ->
      Values.convert(Enum.at(row, i), from, to)
    end)
  end

  defp write_batch(%{cur: %{write: false}} = acc, _cur, _rows), do: acc

  defp write_batch(acc, %{batch: b, done_batches: done} = cur, _rows) when b < done,
    do: %{acc | cur: %{cur | batch: b + 1}}

  defp write_batch(%{ctx: ctx} = acc, cur, rows) do
    spec = cur.spec
    nulls = Enum.map(spec.columns, fn {c, _, _} -> c in spec.deferred end)
    params = Enum.map(rows, &null_deferred(&1, nulls))
    done = cur.rows_done + length(rows)
    on_conflict = Map.get(ctx.conflict, cur.table)

    on(ctx.app, fn ->
      {:ok, _} = Conn.transaction(ctx.app, fn -> commit(ctx, cur, params, done, on_conflict) end)
    end)

    acc = %{acc | cur: %{cur | batch: cur.batch + 1, rows_done: done}, batches: acc.batches + 1}
    acc |> sample(cur, on_conflict, rows) |> maybe_stop()
  end

  # one batch and its checkpoint, in one transaction
  defp commit(ctx, cur, params, done, on_conflict) do
    if params != [], do: Copy.insert(ctx.app, cur.spec, params, on_conflict: on_conflict)
    Copy.checkpoint(ctx.app, ctx.run, cur.table, cur.batch + 1, done, false)
  end

  # the first and last row of each batch, checked in the target by key after the load (`Copy.rows_present?/3`);
  # rows that may have kept the target's version (`:ignore`) are not sampled
  defp sample(acc, _cur, :ignore, _rows), do: acc
  defp sample(acc, %{spec: %{key: k}}, _, _rows) when k in [nil, []], do: acc
  defp sample(acc, _cur, _, []), do: acc

  defp sample(acc, cur, _, rows) do
    picked = Enum.uniq([hd(rows), List.last(rows)])

    %{
      acc
      | samples: Map.update(acc.samples, cur.table, picked, &Enum.take(picked ++ &1, @samples)),
        specs: Map.put_new(acc.specs, cur.table, cur.spec)
    }
  end

  defp null_deferred(row, nulls),
    do: Enum.zip_with(row, nulls, fn v, null? -> if null?, do: nil, else: v end)

  # a killed restore, simulated (tests): the process stops after `stop_after` committed batches
  defp maybe_stop(%{ctx: %{stop_after: n}, batches: b}) when is_integer(n) and b >= n,
    do: throw({:restore_stopped, b})

  defp maybe_stop(acc), do: acc

  # the deferred columns of the converted rows, set after the app DB is in (`fixup/1`)
  defp collect_fixups(acc, %{deferred: []}, _rows), do: acc

  defp collect_fixups(acc, spec, rows) do
    names = Enum.map(spec.columns, &elem(&1, 0))

    items =
      for row <- rows,
          pairs = Enum.zip(names, row),
          sets = for(c <- spec.deferred, do: {c, :proplists.get_value(c, pairs)}),
          Enum.any?(sets, fn {_, v} -> v != nil end),
          do: {spec.name, sets, for(k <- spec.key || [], do: {k, :proplists.get_value(k, pairs)})}

    %{acc | fixups: items ++ acc.fixups}
  end

  @doc "Sets the deferred self-references once every app-DB table is in, then resets Postgres sequences."
  @spec fixup(map) :: :ok
  def fixup(%{ctx: %{write: true} = ctx} = acc) do
    on(ctx.app, fn ->
      {:ok, _} =
        Conn.transaction(ctx.app, fn ->
          Enum.each(acc.fixups, &fixup_row(ctx.app, &1))
          Copy.checkpoint(ctx.app, ctx.run, @fixups, nil, length(acc.fixups), true)
        end)

      if ctx.app.dialect == :postgres, do: Copy.reset_sequences(ctx.app)
    end)

    :ok
  end

  def fixup(_acc), do: :ok

  defp fixup_row(_app, {_table, _sets, []}), do: :ok

  defp fixup_row(app, {table, sets, keys}) do
    {set_sql, i} = assignments(app, sets, 1, ", ")
    {key_sql, _} = assignments(app, keys, i, " AND ")

    Conn.query!(
      app,
      "UPDATE #{Conn.quote_id(table)} SET #{set_sql} WHERE #{key_sql}",
      Enum.map(sets ++ keys, &elem(&1, 1))
    )
  end

  defp assignments(conn, pairs, start, sep) do
    {parts, next} =
      Enum.map_reduce(pairs, start, fn {c, _}, i ->
        {"#{Conn.quote_id(c)} = #{Conn.ph(conn, i)}", i + 1}
      end)

    {Enum.join(parts, sep), next}
  end

  # --- analytics rows -----------------------------------------------------------------------------------------------

  defp analytics_rows(rows, %{cur: cur, ctx: ctx} = acc) do
    kept =
      if ctx.filter,
        do: Enum.filter(rows, &Filter.keep_analytics?(ctx.filter, cur.names, &1)),
        else: rows

    acc = count(acc, cur.path, length(rows), length(kept))
    batch = Map.get(cur, :batch, 0)
    cur = Map.put(cur, :batch, batch + 1)
    token = "restore:#{ctx.run}:#{cur.table}:#{batch}"

    cond do
      not cur.write or kept == [] ->
        %{acc | cur: cur}

      cur.form == "finalized" ->
        merged = Migrate.merge_finals(ctx.analytics, cur.table, kept, token)
        %{acc | cur: Map.update(cur, :merged, merged, &(&1 + merged))}

      true ->
        projected = Enum.map(kept, fn row -> Enum.map(cur.idx, &Enum.at(row, &1)) end)
        :ok = Migrate.write_rows(ctx.analytics, cur.table, cur.cols, projected, token)
        maybe_stop(%{acc | cur: cur, batches: acc.batches + 1})
    end
  end

  defp skip_analytics?(ctx, side, path),
    do: not ctx.write or side == nil or Map.get(ctx.done, path, %{done: false}).done

  # --- entry ends ---------------------------------------------------------------------------------------------------

  defp finish_entry(_meta, _end_meta, %{cur: nil} = acc), do: acc

  defp finish_entry(_meta, _end_meta, %{cur: cur} = acc) do
    acc = if w = cur[:warn], do: %{acc | warnings: acc.warnings ++ [w]}, else: acc
    acc = ensure_counted(acc, cur.path)
    acc = finish(cur, acc)
    %{acc | cur: nil}
  end

  defp finish(%{kind: :app, write: true} = cur, %{ctx: ctx} = acc) do
    on(ctx.app, fn ->
      Copy.checkpoint(ctx.app, ctx.run, cur.table, cur.batch, cur.rows_done, true)
    end)

    acc
  end

  defp finish(%{kind: :analytics, write: true} = cur, %{ctx: ctx} = acc) do
    on(ctx.app, fn -> Copy.checkpoint(ctx.app, ctx.run, cur.path, nil, 0, true) end)
    acc
  end

  defp finish(%{kind: :object, keep: true, fd: nil}, acc), do: %{acc | objects: acc.objects + 1}

  # sobelow_skip ["Traversal.FileModule"]
  # reads and removes the temp file begin/2 made
  defp finish(%{kind: :object, keep: true, fd: fd, tmp: tmp, key: key}, acc) do
    :ok = File.close(fd)

    try do
      case Ket.Storage.put_raw(key, File.stream!(tmp, 1_048_576)) do
        {:ok, n} -> %{acc | objects: acc.objects + 1, object_bytes: acc.object_bytes + n}
        {:error, reason} -> raise "object #{key}: #{inspect(reason)}"
      end
    after
      File.rm(tmp)
    end
  end

  defp finish(%{kind: :config, buf: buf}, acc), do: %{acc | config: IO.iodata_to_binary(buf)}
  defp finish(%{kind: :keyring, buf: buf}, acc), do: %{acc | keyring: IO.iodata_to_binary(buf)}
  defp finish(_cur, acc), do: acc

  @doc "Marks the object section done (a resume skips it)."
  @spec objects_done(map) :: :ok
  def objects_done(%{ctx: %{write: true} = ctx}) do
    on(ctx.app, fn -> Copy.checkpoint(ctx.app, ctx.run, "objects", nil, 0, true) end)
    :ok
  end

  def objects_done(_acc), do: :ok

  defp count(acc, path, n, kept) do
    %{
      acc
      | backup: Map.update(acc.backup, path, n, &(&1 + n)),
        kept: Map.update(acc.kept, path, kept, &(&1 + kept))
    }
  end

  # an entry without rows still counts (0)
  defp ensure_counted(acc, path) do
    if String.starts_with?(path, ["app_db/", "analytics/"]),
      do: count(acc, path, 0, 0),
      else: acc
  end

  @doc false
  # runs `fun` with `conn`'s repo selected, then gives the calling process its own repo back: the target may be a
  # dynamic repo of the live repo module, which the restore keeps using for its own rows
  def on(%Conn{repo: repo} = _conn, fun) do
    prev = repo.get_dynamic_repo()

    try do
      fun.()
    after
      repo.put_dynamic_repo(prev)
    end
  end
end
