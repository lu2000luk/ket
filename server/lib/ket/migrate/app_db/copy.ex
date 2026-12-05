defmodule Ket.Migrate.AppDB.Copy do
  @moduledoc """
  The app DB copy engine of `ket migrate` (11 §10.4): table order, keyset batches, the checkpoint, deferred
  foreign keys, Postgres sequences and the verify step. The source is only ever read.

    * **Order.** Tables in foreign-key order (Kahn over the source's FKs, ties by name), `oban_jobs` last with only
      its `available`/`scheduled`/`retryable` jobs. A self-reference (`environments.identity_link_env_id`) or a
      cycle is broken by copying those columns as NULL and setting them in a fix-up pass once every table is in.
    * **Batches.** Keyset pagination over the primary key (`WHERE (k…) > (…) ORDER BY k… LIMIT n`); a table without
      one pages by `OFFSET` over every column. Each batch is one target transaction that also upserts the table's
      row in `ket_migrate_runs`, so an interrupted run resumes after its last committed batch.
    * **Verify.** Row counts per table plus a comparison of up to 1 000 rows sampled at fixed quantiles of the key
      order (every row, as a multiset, for a table without a key), in each side's logical values
      (`Ket.Migrate.AppDB.Values`).
  """
  # the app DB reader is its own boundary: backups use it without the `ket migrate` engine (and its CLI deps)
  use Boundary, top_level?: true, deps: [Ket.Migrate.AppDB.Conn, Ket.Migrate.AppDB.Values]

  alias Ket.Migrate.AppDB.{Conn, Values}

  @oban_filter "state IN ('available', 'scheduled', 'retryable')"
  @samples 1_000
  @fixups "#fixups"
  @source "#source"

  @doc """
  The copy plan from both sides' `Conn.tables/1`: `{:ok, [spec]}` in copy order, or `{:error, message}` when the
  schemas differ. `only` restricts it to those tables.
  """
  @spec plan(map, map, [String.t()] | nil) :: {:ok, [map]} | {:error, String.t()}
  def plan(src, dst, only) do
    with :ok <- same_schema(src, dst),
         {:ok, names} <- selected(src, only) do
      {order, deferred} = order(src)

      specs =
        for name <- order, name in names do
          t = src[name]
          dst_classes = Map.new(dst[name].columns)

          %{
            name: name,
            columns: for({c, class} <- t.columns, do: {c, class, dst_classes[c]}),
            key: t.key,
            deferred: Map.get(deferred, name, []),
            filter: if(name == "oban_jobs", do: @oban_filter),
            # a NULL into a NOT NULL target column with a default takes the default (oban_jobs.attempted_by)
            defaults: Map.get(dst[name], :defaults, %{})
          }
        end

      {:ok, specs}
    end
  end

  defp same_schema(src, dst) do
    diff = for {name, t} <- src, names(t) != names(dst[name]), do: name

    if diff == [],
      do: :ok,
      else: {:error, "source and target schemas differ in: #{Enum.join(Enum.sort(diff), ", ")}"}
  end

  defp names(nil), do: nil
  defp names(t), do: t.columns |> Enum.map(&elem(&1, 0)) |> Enum.sort()

  defp selected(src, nil), do: {:ok, Map.keys(src)}

  defp selected(src, only) do
    case Enum.reject(only, &Map.has_key?(src, &1)) do
      [] -> {:ok, only}
      unknown -> {:error, "unknown tables: #{Enum.join(unknown, ", ")}"}
    end
  end

  @doc false
  # {names in copy order, %{table => deferred FK columns}}
  @spec order(map) :: {[String.t()], %{String.t() => [String.t()]}}
  def order(tables) do
    {oban, rest} = Map.split(tables, ["oban_jobs"])

    edges =
      for {name, t} <- rest, {col, ref} <- t.fks, Map.has_key?(rest, ref), do: {name, col, ref}

    self = for {name, col, name} <- edges, do: {name, col}
    edges = for {name, col, ref} <- edges, name != ref, do: {name, col, ref}
    {order, broken} = kahn(Enum.sort(Map.keys(rest)), edges, [], [])

    deferred = Enum.group_by(self ++ broken, &elem(&1, 0), &elem(&1, 1))
    {order ++ Map.keys(oban), Map.new(deferred, fn {t, cols} -> {t, Enum.uniq(cols)} end)}
  end

  defp kahn([], _edges, acc, broken), do: {Enum.reverse(acc), broken}

  defp kahn(left, edges, acc, broken) do
    ready = Enum.filter(left, fn t -> not Enum.any?(edges, &(elem(&1, 0) == t)) end)

    case ready do
      [] ->
        # a cycle: copy the first table now, its FKs into the rest are set by the fix-up pass
        [t | _] = left
        {cut, keep} = Enum.split_with(edges, &(elem(&1, 0) == t))

        kahn(
          left -- [t],
          drop_refs(keep, t),
          [t | acc],
          broken ++ Enum.map(cut, &{t, elem(&1, 1)})
        )

      _ ->
        edges = Enum.reduce(ready, edges, &drop_refs(&2, &1))
        kahn(left -- ready, edges, Enum.reverse(ready) ++ acc, broken)
    end
  end

  defp drop_refs(edges, t), do: Enum.reject(edges, &(elem(&1, 2) == t))

  # --- checkpoint ---------------------------------------------------------------------------------------------------

  @doc "Creates `ket_migrate_runs` in the target."
  @spec ensure_runs(Conn.t()) :: :ok
  def ensure_runs(dst) do
    Conn.query!(dst, """
    CREATE TABLE IF NOT EXISTS ket_migrate_runs (
      run_id TEXT NOT NULL, table_name TEXT NOT NULL, last_key TEXT, rows_done BIGINT NOT NULL DEFAULT 0,
      done INTEGER NOT NULL DEFAULT 0, started_at BIGINT NOT NULL, updated_at BIGINT NOT NULL,
      PRIMARY KEY (run_id, table_name))
    """)

    :ok
  end

  @doc """
  The target's run: `{run_id, %{table => %{last_key, rows_done, done}}}`, or nil. With `run`, only that run's rows
  (a restore's `rst_…` checkpoints next to other runs).
  """
  @spec run_state(Conn.t(), String.t() | nil) :: {String.t(), map} | nil
  def run_state(dst, run \\ nil) do
    {where, params} = if run, do: {" WHERE run_id = #{Conn.ph(dst, 1)}", [run]}, else: {"", []}

    case Conn.query(
           dst,
           "SELECT run_id, table_name, last_key, rows_done, done FROM ket_migrate_runs" <> where,
           params
         ) do
      {:ok, %{rows: [[run | _] | _] = rows}} ->
        {run,
         Map.new(rows, fn [_, t, key, n, done] ->
           {t, %{last_key: decode_key(key), rows_done: n, done: done in [1, true]}}
         end)}

      _ ->
        nil
    end
  end

  defp encode_key(nil), do: nil
  defp encode_key(key), do: key |> :erlang.term_to_binary() |> Base.encode64()
  defp decode_key(nil), do: nil

  # written by this command into the operator's own target DB; :safe creates no atoms
  # sobelow_skip ["Misc.BinToTerm"]
  defp decode_key(text), do: text |> Base.decode64!() |> :erlang.binary_to_term([:safe])

  @doc """
  Upserts `table`'s checkpoint of `run` in `ket_migrate_runs`: the last key (any term), rows done and the done flag.
  Restores (13 §8.5) checkpoint the same table under `run_id = rst_…`.
  """
  @spec checkpoint(Conn.t(), String.t(), String.t(), term, non_neg_integer, boolean) :: map
  def checkpoint(dst, run, table, key, rows_done, done) do
    now = System.system_time(:millisecond)
    ps = Enum.map_join(1..7, ", ", &Conn.ph(dst, &1))

    Conn.query!(
      dst,
      """
      INSERT INTO ket_migrate_runs (run_id, table_name, last_key, rows_done, done, started_at, updated_at)
      VALUES (#{ps}) ON CONFLICT (run_id, table_name) DO UPDATE SET last_key = excluded.last_key,
      rows_done = excluded.rows_done, done = excluded.done, updated_at = excluded.updated_at
      """,
      [run, table, encode_key(key), rows_done, if(done, do: 1, else: 0), now, now]
    )
  end

  @doc "The checkpoint row holding the source's row counts when the run started."
  @spec source_key :: String.t()
  def source_key, do: @source

  @doc "Records the source's row counts for `run`, so a resume can tell the source changed (first write wins)."
  @spec fingerprint(Conn.t(), String.t(), map) :: :ok
  def fingerprint(dst, run, counts) do
    case run_state(dst) do
      {^run, %{@source => _}} -> :ok
      _ -> checkpoint(dst, run, @source, counts, 0, true)
    end

    :ok
  end

  @doc "Rows in the target's Ket tables of `specs` (0 for an empty target)."
  @spec target_rows(Conn.t(), [map]) :: non_neg_integer
  def target_rows(dst, specs), do: Enum.sum(for s <- specs, do: count(dst, s.name, nil))

  @doc "Empties the target's tables of `specs` (children first) and its checkpoints (`--restart`)."
  @spec truncate(Conn.t(), [map]) :: :ok
  def truncate(dst, specs) do
    {:ok, _} =
      Conn.transaction(dst, fn ->
        # deferred self-references would block the delete on Postgres
        for s <- specs,
            c <- s.deferred,
            do: Conn.query!(dst, "UPDATE #{q(s.name)} SET #{q(c)} = NULL")

        for s <- Enum.reverse(specs), do: Conn.query!(dst, "DELETE FROM #{q(s.name)}")
        Conn.query!(dst, "DELETE FROM ket_migrate_runs")
      end)

    :ok
  end

  @doc "Source row count of a table (with its filter)."
  @spec count(Conn.t(), String.t(), String.t() | nil) :: non_neg_integer
  def count(conn, table, filter) do
    where = if filter, do: " WHERE " <> filter, else: ""
    %{rows: [[n]]} = Conn.query!(conn, "SELECT count(*) FROM #{q(table)}#{where}")
    n
  end

  # --- copy ---------------------------------------------------------------------------------------------------------

  @doc """
  Copies `specs` from `src` to `dst` under `run`, resuming from `state` (the `run_state/1` map). `notify` gets
  `{:table, name, rows_done}`, `{:batch, name, rows_done}` and `{:done, name, rows_done}`.
  """
  @spec copy(Conn.t(), Conn.t(), [map], String.t(), map, pos_integer, (tuple -> any)) :: :ok
  def copy(src, dst, specs, run, state, batch, notify) do
    for spec <- specs do
      cp = Map.get(state, spec.name, %{last_key: nil, rows_done: 0, done: false})
      notify.({:table, spec.name, cp.rows_done})

      n =
        if cp.done,
          do: cp.rows_done,
          else: copy_table(src, dst, spec, run, cp.last_key, cp.rows_done, batch, notify)

      notify.({:done, spec.name, n})
    end

    unless match?(%{done: true}, state[@fixups]) do
      Enum.each(specs, &fixup(src, dst, &1, batch))
      checkpoint(dst, run, @fixups, nil, 0, true)
    end

    if dst.dialect == :postgres, do: reset_sequences(dst)
    :ok
  end

  defp copy_table(src, dst, spec, run, last_key, done, batch, notify) do
    rows = read(src, spec, spec.filter, last_key, done, batch)

    if rows == [] do
      checkpoint(dst, run, spec.name, last_key, done, true)
      done
    else
      key = if spec.key, do: key_of(spec, List.last(rows))
      done = done + length(rows)

      {:ok, _} =
        Conn.transaction(dst, fn ->
          insert(dst, spec, Enum.map(rows, &convert(spec, &1, spec.deferred)))
          checkpoint(dst, run, spec.name, key, done, false)
        end)

      notify.({:batch, spec.name, done})
      copy_table(src, dst, spec, run, key, done, batch, notify)
    end
  end

  # source rows after `last_key` (keyset) or `offset` (no key), canonical source values
  defp read(conn, spec, filter, last_key, offset, limit, columns \\ nil) do
    cols = columns || Enum.map(spec.columns, &elem(&1, 0))
    {cursor, params} = cursor(conn, spec, last_key)
    where = Enum.reject([filter, cursor], &is_nil/1)
    where = if where == [], do: "", else: " WHERE " <> Enum.join(where, " AND ")

    {order, page} =
      if spec.key,
        do: {Enum.map_join(spec.key, ", ", &q/1), ""},
        else: {Enum.map_join(cols, ", ", &q/1), " OFFSET #{offset}"}

    sql =
      "SELECT #{select_list(conn, cols)} FROM #{q(spec.name)}#{where} ORDER BY #{order} LIMIT #{limit}#{page}"

    conn |> Conn.query!(sql, params) |> Map.fetch!(:rows) |> Enum.map(&decode(conn, &1))
  end

  defp cursor(_conn, %{key: nil}, _), do: {nil, []}
  defp cursor(_conn, _spec, nil), do: {nil, []}

  defp cursor(conn, spec, key) do
    ps = Enum.map_join(1..length(key), ", ", &Conn.ph(conn, &1))
    cols = Enum.map_join(spec.key, ", ", &q/1)
    {"(#{cols}) > (#{ps})", Enum.map(key, &self_param(conn, &1))}
  end

  defp self_param(%{dialect: :sqlite}, v), do: Values.convert(v, :sqlite, :sqlite)
  defp self_param(_conn, v), do: v

  defp select_list(%{dialect: :sqlite}, cols),
    do: Enum.map_join(cols, ", ", &"#{q(&1)}, typeof(#{q(&1)})")

  defp select_list(_conn, cols), do: Enum.map_join(cols, ", ", &q/1)

  defp decode(%{dialect: :sqlite}, row) do
    row
    |> Enum.chunk_every(2)
    |> Enum.map(fn [v, type] -> if type == "blob", do: {:blob, v}, else: v end)
  end

  defp decode(_conn, row), do: row

  defp key_of(spec, row) do
    names = Enum.map(spec.columns, &elem(&1, 0))
    for k <- spec.key, do: Enum.at(row, Enum.find_index(names, &(&1 == k)))
  end

  defp convert(spec, row, nulls) do
    Enum.zip_with(spec.columns, row, fn {name, from, to}, v ->
      if name in nulls, do: nil, else: Values.convert(v, from, to)
    end)
  end

  @doc """
  Inserts `rows` (target params in `spec.columns` order) into `spec.name` in multi-row statements; a NULL into a
  column of `spec.defaults` takes its default. `on_conflict: :ignore` skips rows whose key exists (a restore
  keeps the target's audit rows and shared members, 13 §8.3, §8.7); `on_conflict: :update` overwrites them by
  `spec.key`.
  """
  @spec insert(Conn.t(), map, [list], keyword) :: :ok
  def insert(dst, spec, rows, opts \\ []) do
    cols = Enum.map(spec.columns, &elem(&1, 0))
    tail = conflict(opts[:on_conflict], cols, spec)
    per = max(1, min(500, div(30_000, length(cols))))

    for chunk <- Enum.chunk_every(rows, per) do
      {values, _} =
        Enum.map_reduce(chunk, 1, fn _row, i ->
          {"(" <> Enum.map_join(Enum.with_index(cols, i), ", ", &value_sql(dst, spec, &1)) <> ")",
           i + length(cols)}
        end)

      Conn.query!(
        dst,
        "INSERT INTO #{q(spec.name)} (#{Enum.map_join(cols, ", ", &q/1)}) VALUES #{Enum.join(values, ", ")}#{tail}",
        Enum.concat(chunk)
      )
    end

    :ok
  end

  defp conflict(:ignore, _cols, _spec), do: " ON CONFLICT DO NOTHING"

  # a restore's `replace` of the scope's own orgs/projects/environments rows: kept rows reference them (13 §8.3)
  defp conflict(:update, cols, %{key: [_ | _] = key}) do
    case cols -- key do
      [] ->
        " ON CONFLICT DO NOTHING"

      rest ->
        " ON CONFLICT (#{Enum.map_join(key, ", ", &q/1)}) DO UPDATE SET " <>
          Enum.map_join(rest, ", ", &"#{q(&1)} = excluded.#{q(&1)}")
    end
  end

  defp conflict(_, _cols, _spec), do: ""

  defp value_sql(dst, spec, {col, i}) do
    case spec.defaults do
      %{^col => default} -> "COALESCE(#{Conn.ph(dst, i)}, #{default})"
      _ -> Conn.ph(dst, i)
    end
  end

  # sets the deferred FK columns once every table is in; idempotent, so a resumed run simply repeats it
  defp fixup(_src, _dst, %{deferred: []}, _batch), do: :ok

  defp fixup(src, dst, spec, batch) do
    if spec.key == nil, do: raise("#{spec.name} has deferred foreign keys but no primary key")
    nonnull = "(" <> Enum.map_join(spec.deferred, " OR ", &"#{q(&1)} IS NOT NULL") <> ")"
    filter = Enum.join(Enum.reject([spec.filter, nonnull], &is_nil/1), " AND ")
    fixup_batches(src, dst, spec, filter, nil, batch)
  end

  defp fixup_batches(src, dst, spec, filter, last_key, batch) do
    case read(src, spec, filter, last_key, 0, batch) do
      [] ->
        :ok

      rows ->
        {:ok, _} = Conn.transaction(dst, fn -> Enum.each(rows, &fixup_row(dst, spec, &1)) end)
        fixup_batches(src, dst, spec, filter, key_of(spec, List.last(rows)), batch)
    end
  end

  defp fixup_row(dst, spec, row) do
    converted = Enum.zip(Enum.map(spec.columns, &elem(&1, 0)), convert(spec, row, []))
    sets = for c <- spec.deferred, do: {c, :proplists.get_value(c, converted)}
    keys = for k <- spec.key, do: {k, :proplists.get_value(k, converted)}
    {set_sql, i} = assignments(dst, sets, 1, ", ")
    {key_sql, _} = assignments(dst, keys, i, " AND ")

    Conn.query!(
      dst,
      "UPDATE #{q(spec.name)} SET #{set_sql} WHERE #{key_sql}",
      Enum.map(sets ++ keys, &elem(&1, 1))
    )
  end

  defp assignments(conn, pairs, start, sep) do
    {parts, next} =
      Enum.map_reduce(pairs, start, fn {c, _}, i -> {"#{q(c)} = #{Conn.ph(conn, i)}", i + 1} end)

    {Enum.join(parts, sep), next}
  end

  @doc false
  # explicit ids leave a serial's sequence behind: point each at max + 1 (also after a restore)
  def reset_sequences(dst) do
    %{rows: rows} =
      Conn.query!(dst, """
      SELECT quote_ident(c.relname), a.attname
      FROM pg_attribute a
      JOIN pg_class c ON c.oid = a.attrelid
      JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname = current_schema() AND c.relkind = 'r' AND a.attnum > 0 AND NOT a.attisdropped
        AND pg_get_serial_sequence(quote_ident(c.relname), a.attname) IS NOT NULL
      """)

    for [table, col] <- rows do
      Conn.query!(
        dst,
        "SELECT setval(pg_get_serial_sequence($1, $2), (SELECT COALESCE(MAX(#{q(col)}), 0) + 1 FROM #{table}), false)",
        [table, col]
      )
    end

    :ok
  end

  # --- verify -------------------------------------------------------------------------------------------------------

  @doc "Tables whose count or sampled rows differ, `[{table, reason}]` (empty when the target matches)."
  @spec verify(Conn.t(), Conn.t(), [map], pos_integer) :: [{String.t(), String.t()}]
  def verify(src, dst, specs, batch) do
    Enum.flat_map(specs, fn spec ->
      n = count(src, spec.name, spec.filter)
      m = count(dst, spec.name, nil)

      cond do
        n != m ->
          [{spec.name, "#{n} source rows, #{m} target rows"}]

        spec.key == nil and multiset(src, spec, batch) != multiset(dst, target_spec(spec), batch) ->
          [{spec.name, "rows differ"}]

        spec.key != nil and not samples_match?(src, dst, spec, n, batch) ->
          [{spec.name, "sampled rows differ"}]

        true ->
          []
      end
    end)
  end

  # the target read with its own classes, no filter: its rows are already the filtered ones
  defp target_spec(spec),
    do: %{spec | filter: nil, columns: for({c, _, to} <- spec.columns, do: {c, to, to})}

  defp multiset(conn, spec, batch) do
    conn
    |> all_rows(spec, nil, 0, batch, [])
    |> Enum.map(fn row -> spec |> convert(row, []) |> comparable(spec) end)
    |> Enum.sort()
  end

  defp all_rows(conn, spec, key, offset, batch, acc) do
    case read(conn, spec, spec.filter, key, offset, batch) do
      [] ->
        acc

      rows ->
        next = if spec.key, do: key_of(spec, List.last(rows))
        all_rows(conn, spec, next, offset + length(rows), batch, rows ++ acc)
    end
  end

  defp samples_match?(_src, _dst, _spec, 0, _batch), do: true

  defp samples_match?(src, dst, spec, n, batch) do
    m = min(n, @samples)
    positions = MapSet.new(0..(m - 1), &div(&1 * n, m))
    sampled = sample(src, spec, positions, nil, 0, batch, [])

    sampled
    |> Enum.chunk_every(100)
    |> Enum.all?(fn chunk -> chunk_matches?(dst, spec, chunk) end)
  end

  defp sample(src, spec, positions, key, seen, batch, acc) do
    case read(src, spec, spec.filter, key, seen, batch) do
      [] ->
        acc

      rows ->
        picked =
          rows
          |> Enum.with_index(seen)
          |> Enum.filter(fn {_, i} -> MapSet.member?(positions, i) end)
          |> Enum.map(fn {row, _} -> convert(spec, row, []) end)

        sample(
          src,
          spec,
          positions,
          key_of(spec, List.last(rows)),
          seen + length(rows),
          batch,
          picked ++ acc
        )
    end
  end

  @doc """
  True when every row of `rows` (target params in `spec.columns` order, `spec.key` set) is in `dst` with the same
  logical values (the sampled checksums of a restore's verify, 13 §8.5).
  """
  @spec rows_present?(Conn.t(), map, [list]) :: boolean
  def rows_present?(dst, spec, rows),
    do: rows |> Enum.chunk_every(100) |> Enum.all?(&chunk_matches?(dst, spec, &1))

  defp chunk_matches?(dst, spec, rows) do
    names = Enum.map(spec.columns, &elem(&1, 0))
    idx = for k <- spec.key, do: Enum.find_index(names, &(&1 == k))
    keys = Enum.map(rows, fn row -> Enum.map(idx, &Enum.at(row, &1)) end)

    {ors, params} =
      Enum.map_reduce(Enum.with_index(keys), [], fn {key, r}, acc ->
        base = r * length(spec.key)

        cond_sql =
          spec.key
          |> Enum.with_index(1)
          |> Enum.map_join(" AND ", fn {k, j} -> "#{q(k)} = #{Conn.ph(dst, base + j)}" end)

        {"(" <> cond_sql <> ")", acc ++ key}
      end)

    found =
      dst
      |> Conn.query!(
        "SELECT #{select_list(dst, names)} FROM #{q(spec.name)} WHERE #{Enum.join(ors, " OR ")}",
        params
      )
      |> Map.fetch!(:rows)
      |> Map.new(fn row ->
        row = Enum.map(decode(dst, row), &Values.normalize/1)
        {Enum.map(idx, &Enum.at(row, &1)), row}
      end)

    Enum.all?(rows, fn row ->
      norm = Enum.map(row, &Values.normalize/1)
      found = Map.get(found, Enum.map(idx, &Enum.at(norm, &1)))
      found != nil and defaulted(spec, norm, found) == norm
    end)
  end

  # a column the target filled with its default compares as the source's NULL
  defp defaulted(spec, source, target) do
    [spec.columns, source, target]
    |> Enum.zip_with(fn [{c, _, _}, s, t] ->
      if s == nil and Map.has_key?(spec.defaults, c), do: nil, else: t
    end)
  end

  # without a key the rows are compared as multisets, minus the columns a default may have filled
  defp comparable(row, spec) do
    spec.columns
    |> Enum.zip(row)
    |> Enum.reject(fn {{c, _, _}, _} -> Map.has_key?(spec.defaults, c) end)
    |> Enum.map(fn {_, v} -> Values.normalize(v) end)
  end

  defp q(name), do: Conn.quote_id(name)
end
