defmodule Ket.Compliance.DSR.CH do
  @moduledoc """
  Analytics side of the DSR stores (06 §5.6.3): which columns of a table hold subject ids, and the coalesced
  deletes, pseudonymizations, counts and exports over them, on the active analytics backend (`Ket.Analytics`; the
  SQL comes from its dialect, so ClickHouse runs the statements it always did and DuckDB its own, #195).

  The subject columns of each table come from its migration header (`-- ket:dsr subject_columns=a,b mode=…` or
  `exempt=<reason>`, the comment block above its `CREATE TABLE`), read at compile time from
  `priv/ch/migrations`. A column maps to a set field by name: `user_id`, `from_user_id`, `to_user_id` → `user_ids`;
  `device_id` → `device_ids`; `app_user_id` → `app_user_ids`; `anonymous_id` → `anonymous_ids`; `distinct_id`,
  `from_distinct_id` → both string id lists.

  `delete/3`: per table one `DELETE FROM t WHERE env_id = … AND (c1 IN … OR c2 IN …)` over the union of the sets
  (lightweight, waited for: the rows are invisible when it returns), after a `count()` of what it removes. As built
  (Milestone E): spike C-S3 skipped (no measurements), default = lightweight `DELETE` through the delete batcher,
  one statement per table (no per-partition split; shortcut: a non-replicated install with huge tables gets the
  `IN PARTITION` split when C-S3 / OXU-346 measures the need). Opts: `before` (unix ms) limits tables with a known
  timestamp column to rows at or before it (SweepLate); `conn`.

  Deletes are `Ket.Analytics.delete/3` (ClickHouse: lightweight, waited for; DuckDB: transactional, in slices);
  pseudonymization is `Ket.Analytics.update/4` (a mutation waited for on ClickHouse, a plain `UPDATE` on DuckDB).
  Both pass `mark: true`: on DuckDB the physical purge then rebuilds the database file.

  Connection: `opts[:conn]`, else `config :ket, Ket.Compliance.DSR, conn:`, else `:write`.
  shortcut: one statement per local table, like retention (06 §5.5.2); a sharded cluster needs it per shard.
  """
  alias Ket.Analytics.Schema
  alias Ket.Compliance.{ExportSink, Subject}
  alias Ket.Error

  @dir Path.expand("../../../../priv/ch/migrations", __DIR__)
  @files @dir |> Path.join("*.sql") |> Path.wildcard() |> Enum.sort()
  for f <- @files, do: @external_resource(f)

  # @external_resource only tracks files that existed: recompile when a migration is added or removed
  @doc false
  def __mix_recompile__?,
    do: @dir |> Path.join("*.sql") |> Path.wildcard() |> Enum.sort() != @files

  @headers (for file <- @files, reduce: %{} do
              acc ->
                sql = File.read!(file)
                lines = String.split(sql, ~r/\r?\n/)

                create =
                  ~r/^[[:blank:]]*CREATE\s+TABLE\s+(?:IF\s+NOT\s+EXISTS\s+)?(?:ket|\{database\})\.(\w+)/m

                for [{start, _}, {ts, tl}] <- Regex.scan(create, sql, return: :index),
                    into: acc do
                  table = binary_part(sql, ts, tl)
                  row = sql |> binary_part(0, start) |> String.split("\n") |> length()

                  header =
                    lines
                    |> Enum.take(row - 1)
                    |> Enum.reverse()
                    |> Enum.take_while(&String.match?(&1, ~r/^\s*--/))
                    |> Enum.join("\n")

                  dsr =
                    case Regex.run(~r/--\s*ket:dsr\s+(subject_columns|exempt)=(\S+)/, header) do
                      [_, "subject_columns", cols] -> {:subject, String.split(cols, ",")}
                      [_, "exempt", reason] -> {:exempt, reason}
                      nil -> :missing
                    end

                  {table, dsr}
                end
            end)

  # the timestamp of each table's rows, for the SweepLate re-run (`before`)
  @ts Map.new(
        ~w(events heatmap_points crash_occurrences feedback feedback_texts ai_requests ai_bodies
           script_invocations revenue_events policy_assignments release_sessions ai_satisfaction_estimates
           object_refs user_kv_changes otel_spans otel_logs request_traces deliveries),
        &{&1, "ts"}
      )

  @uuid_cols %{"user_id" => :u, "from_user_id" => :u, "to_user_id" => :u, "device_id" => :d}
  @string_cols %{
    "app_user_id" => :p,
    "anonymous_id" => :a,
    "distinct_id" => :x,
    "from_distinct_id" => :x
  }
  @page 50_000

  # tables whose rows (also) belong to a subject table's rows: {link column, parent table}; `edge_http_logs` has its
  # own `user_id` too, and its rows matched to an erased subject's request traces go by `request_id` (27 §10.1)
  @linked %{
    "script_logs" => {"inv_id", "script_invocations"},
    "edge_http_logs" => {"request_id", "request_traces"}
  }

  @doc "Every ClickHouse table of the migrations with its `-- ket:dsr` header: `{:subject, cols} | {:exempt, why}`."
  @spec headers() :: %{String.t() => {:subject, [String.t()]} | {:exempt, String.t()} | :missing}
  def headers, do: @headers

  @doc "The subject columns of `table` (raises for a table without a `subject_columns` header)."
  @spec columns(String.t()) :: [String.t()]
  def columns(table) do
    case @headers do
      %{^table => {:subject, cols}} -> cols
      _ -> raise ArgumentError, "#{table} has no ket:dsr subject_columns header"
    end
  end

  @doc "Deletes the rows of `subjects` (one env) from `tables`; returns the rows removed."
  @spec delete([String.t()], [Subject.t()], keyword()) ::
          {:ok, non_neg_integer()} | {:error, Error.t()}
  def delete(_tables, [], _opts), do: {:ok, 0}

  def delete(tables, subjects, opts) do
    fold(tables, & &1, Subject.union(subjects), opts, 0, fn table, cond, params, acc ->
      with {:ok, [[n]]} <- query(opts, "SELECT count(*) FROM #{table} WHERE #{cond}", params),
           :ok <- delete_rows(opts, table, n, cond, params),
           do: {:ok, acc + n}
    end)
  end

  # a backend that keeps a canonical map beside `user_id_overrides` (Doris, `canon: :join`) re-syncs it on every
  # delete, so a retry after a failed map sync (the overrides already gone) still drops the erased ids from it
  defp delete_rows(opts, "user_id_overrides" = table, 0, cond, params) do
    if Ket.Analytics.capabilities().canon == :join,
      do: delete_rows(opts, table, 1, cond, params),
      else: :ok
  end

  defp delete_rows(_opts, _table, 0, _cond, _params), do: :ok

  defp delete_rows(opts, table, _n, cond, params),
    do: write(fn -> Ket.Analytics.delete(table, {cond, params}, conn: conn(opts), mark: true) end)

  @doc """
  Replaces the ids of `subjects` (one env) in `tables`' subject columns with their pseudonyms (`pseudonym/3`) and
  keeps the rows (consent proof, OD-22); waited for, so the ids are gone when it returns. Returns the rows changed.
  """
  @spec pseudonymize([String.t()], [Subject.t()], keyword()) ::
          {:ok, non_neg_integer()} | {:error, Error.t()}
  def pseudonymize(_tables, [], _opts), do: {:ok, 0}

  def pseudonymize(tables, subjects, opts) do
    s = Subject.union(subjects)

    fold(tables, & &1, s, opts, 0, fn table, cond, params, acc ->
      with {:ok, [[n]]} <- query(opts, "SELECT count(*) FROM #{table} WHERE #{cond}", params),
           :ok <- update_rows(opts, table, n, s.env_id, cond, params),
           do: {:ok, acc + n}
    end)
  end

  defp update_rows(_opts, _table, 0, _env_id, _cond, _params), do: :ok

  defp update_rows(opts, table, _n, env_id, cond, params) do
    cols =
      for col <- columns(table),
          {p, type} <- [param(col)],
          params[Atom.to_string(p)] != [],
          do: {col, p, type}

    d = Ket.Analytics.dialect()

    sets =
      Enum.map_join(cols, ", ", fn {col, p, type} ->
        "#{col} = " <> d.lookup(col, "{#{p}:Array(#{type})}", "{#{p}_h:Array(#{type})}")
      end)

    hashes =
      for {_col, p, type} <- Enum.uniq_by(cols, &elem(&1, 1)), into: %{} do
        k = Atom.to_string(p)
        {k <> "_h", Enum.map(params[k], &pseudonym(env_id, type, &1))}
      end

    write(fn ->
      Ket.Analytics.update(table, sets, {cond, Map.merge(params, hashes)},
        conn: conn(opts),
        mark: true
      )
    end)
  end

  # a write of `Ket.Analytics` (waited for), its error neutral
  defp write(fun) do
    case fun.() do
      :ok -> :ok
      {:error, e} -> {:error, Error.ch_unavailable(__MODULE__, e)}
    end
  catch
    :exit, _ -> {:error, Error.new(:unavailable, "analytics store unavailable")}
  end

  @doc "The stable pseudonym of id `value` in `env_id`: a UUID or `dsr:<hex>` of the subject HMAC."
  @spec pseudonym(String.t(), String.t(), String.t()) :: String.t()
  def pseudonym(env_id, "UUID", value) do
    <<b::binary-16, _::binary>> = Subject.hash(env_id, "pseudonym:", value)
    Ecto.UUID.load!(b)
  end

  def pseudonym(env_id, "String", value),
    do: "dsr:" <> Base.encode16(Subject.hash(env_id, "pseudonym:", value), case: :lower)

  @doc "The tables erased through a parent table's rows (`linked/3`), for the physical purge."
  @spec linked_tables() :: [String.t()]
  def linked_tables, do: Map.keys(@linked)

  @doc """
  `{condition, params}` for the rows of linked table `table` (`script_logs`, `edge_http_logs`) whose link column is in
  the subject's parent rows (`script_invocations`, `request_traces`), nil when the set matches no parent column.
  """
  @spec linked(String.t(), Subject.t(), keyword()) :: {String.t(), map()} | nil
  def linked(table, subject, opts) do
    {col, parent} = Map.fetch!(@linked, table)

    with {cond, params} <- where(parent, subject, opts),
         do:
           {"env_id = {env:UUID} AND #{col} IN (SELECT #{col} FROM #{parent} WHERE #{cond})",
            params}
  end

  @doc "Deletes the linked rows of `table` for `subjects` (before their parent rows go). Returns the rows removed."
  @spec delete_linked(String.t(), [Subject.t()], keyword()) ::
          {:ok, non_neg_integer()} | {:error, Error.t()}
  def delete_linked(_table, [], _opts), do: {:ok, 0}

  def delete_linked(table, subjects, opts) do
    case linked(table, Subject.union(subjects), opts) do
      nil ->
        {:ok, 0}

      {cond, params} ->
        with {:ok, [[n]]} <- query(opts, "SELECT count(*) FROM #{table} WHERE #{cond}", params),
             :ok <- delete_rows(opts, table, n, cond, params),
             do: {:ok, n}
    end
  end

  @doc "The linked rows of `table` still visible for `subject`."
  @spec count_linked(String.t(), Subject.t(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, Error.t()}
  def count_linked(table, subject, opts \\ []) do
    case linked(table, subject, opts) do
      nil ->
        {:ok, 0}

      {cond, params} ->
        with {:ok, [[n]]} <- query(opts, "SELECT count(*) FROM #{table} WHERE #{cond}", params),
             do: {:ok, n}
    end
  end

  # the event property columns a limit on sensitive information clears ({column, JSON text?}); `payload`s of crashes
  # are left to their retention
  @properties %{
    "events" => [{"properties", false}, {"user_set", true}],
    "crash_occurrences" => [{"properties", false}],
    "feedback" => [{"properties", false}],
    "ai_requests" => [{"properties", false}],
    "revenue_events" => [{"properties", true}]
  }

  @doc """
  Removes property `keys` from the stored rows of `subject` (14 §14.1 `limit_sensitive`): from the property columns
  of its events, crashes, feedback, AI requests and revenue events, and its `user_properties` rows of those keys.
  Waited for. Returns the rows rewritten or removed.
  """
  @spec drop_properties(Subject.t(), [String.t()], keyword()) ::
          {:ok, non_neg_integer()} | {:error, Error.t()}
  def drop_properties(subject, keys, opts \\ [])
  def drop_properties(_subject, [], _opts), do: {:ok, 0}

  def drop_properties(%Subject{} = s, keys, opts) do
    d = Ket.Analytics.dialect()

    update = fn {table, cols}, cond, params, acc ->
      sets =
        Enum.map_join(cols, ", ", fn {c, text?} -> "#{c} = #{d.json_drop(c, keys, text?)}" end)

      with {:ok, [[n]]} <- query(opts, "SELECT count(*) FROM #{table} WHERE #{cond}", params),
           :ok <- rewrite_rows(opts, table, n, sets, cond, params),
           do: {:ok, acc + n}
    end

    profile = fn table, cond, params, acc ->
      cond = "#{cond} AND #{d.in_list("key", "{keys:Array(String)}")}"
      params = Map.put(params, "keys", keys)

      with {:ok, [[n]]} <- query(opts, "SELECT count(*) FROM #{table} WHERE #{cond}", params),
           :ok <- delete_rows(opts, table, n, cond, params),
           do: {:ok, acc + n}
    end

    with {:ok, n} <- fold(Enum.sort(@properties), &elem(&1, 0), s, opts, 0, update),
         do: fold(["user_properties"], & &1, s, opts, n, profile)
  end

  defp rewrite_rows(_opts, _table, 0, _sets, _cond, _params), do: :ok

  defp rewrite_rows(opts, table, _n, sets, cond, params),
    do:
      write(fn ->
        Ket.Analytics.update(table, sets, {cond, params}, conn: conn(opts), mark: true)
      end)

  @doc "The rows of `subject` still visible in `tables` (0 = logically erased)."
  @spec count([String.t()], Subject.t(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, Error.t()}
  def count(tables, subject, opts \\ []) do
    fold(tables, & &1, subject, opts, 0, fn table, cond, params, acc ->
      with {:ok, [[n]]} <- query(opts, "SELECT count(*) FROM #{table} WHERE #{cond}", params),
           do: {:ok, acc + n}
    end)
  end

  # folds `fun.(item, condition, params, acc)` over the items whose table (`table_of`) has columns the set matches
  defp fold(items, table_of, subject, opts, acc0, fun) do
    Enum.reduce_while(items, {:ok, acc0}, fn item, {:ok, acc} ->
      with {cond, params} <- where(table_of.(item), subject, opts),
           {:ok, acc} <- fun.(item, cond, params, acc) do
        {:cont, {:ok, acc}}
      else
        nil -> {:cont, {:ok, acc}}
        e -> {:halt, error(e)}
      end
    end)
  end

  @doc """
  Writes `subject`'s rows of `tables` (subject or linked tables) to `sink` as `<store>.<table>` JSON lines
  (aggregate-state columns left out), pages of 50,000 in sorting-key order. Returns the rows written.
  shortcut: OFFSET pages over the sorting key, not a keyset seek; rows arriving mid-export can shift a page.
  """
  @spec export(String.t(), [String.t()], Subject.t(), ExportSink.t(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, Error.t()}
  def export(store, tables, subject, sink, opts \\ []) do
    Enum.reduce_while(tables, {:ok, 0}, fn table, {:ok, acc} ->
      case export_table(store, table, subject, sink, opts) do
        {:ok, n} -> {:cont, {:ok, acc + n}}
        e -> {:halt, e}
      end
    end)
  end

  defp export_table(store, table, subject, sink, opts) do
    found =
      if Map.has_key?(@linked, table),
        do: linked(table, subject, opts),
        else: where(table, subject, opts)

    with {cond, params} <- found || :none,
         {:ok, cols, order} <- shape(opts, table) do
      sql = """
      SELECT #{Ket.Analytics.dialect().json_row(cols)} FROM #{table}
      WHERE #{cond} ORDER BY #{order} LIMIT #{@page} OFFSET {off:UInt64}
      """

      page(opts, sql, params, sink, "#{store}.#{table}", 0)
    else
      :none -> {:ok, 0}
      e -> error(e)
    end
  end

  defp page(opts, sql, params, sink, part, off) do
    case query(opts, sql, Map.put(params, "off", off)) do
      {:ok, rows} ->
        :ok = ExportSink.write_lines(sink, part, Enum.map(rows, &hd/1))

        if length(rows) == @page,
          do: page(opts, sql, params, sink, part, off + @page),
          else: {:ok, off + length(rows)}

      e ->
        error(e)
    end
  end

  # the table's plain columns (no aggregate states) as the backend reports them, and its sorting key's columns
  # (`Ket.Analytics.Schema`; key expressions such as `toDate(ts)` dropped: the columns after them keep the order
  # total), all columns when it has none
  defp shape(opts, table) do
    with {:ok, described} <- describe(opts, table) do
      # DuckDB's merged rollups keep each argMin/argMax column's key beside it (`<col>__k`): not row data
      cols =
        for [c, type] <- described,
            not String.starts_with?(type, "AggregateFunction"),
            not String.ends_with?(c, "__k"),
            do: c

      d = Ket.Analytics.dialect()
      key = Enum.filter(key_columns(table), &(&1 in cols))
      {:ok, cols, Enum.map_join(if(key == [], do: cols, else: key), ", ", &d.quote_ident/1)}
    end
  end

  defp key_columns(table) do
    case Schema.table(table) do
      %{order_by: key} when is_binary(key) ->
        key
        |> String.trim()
        |> String.trim_leading("(")
        |> String.trim_trailing(")")
        |> split_key()

      _ ->
        []
    end
  end

  defp split_key(key),
    do: for(p <- String.split(key, ","), p = String.trim(p), p =~ ~r/\A\w+\z/, do: p)

  defp describe(opts, table) do
    case Ket.Analytics.describe(table, conn: conn(opts)) do
      {:ok, rows} -> {:ok, rows}
      {:error, e} -> {:error, Error.ch_unavailable(__MODULE__, e)}
    end
  catch
    :exit, _ -> {:error, Error.new(:unavailable, "analytics store unavailable")}
  end

  @doc """
  Deletes the objects whose keys `{table, key_array_expression}` pairs name for `subjects` (before their rows go:
  the rows are the only record of the keys). A failed delete keeps every row (`unavailable`, the job retries).
  The expression is SQL both dialects read (a list literal such as `[ctx_ref]`) or `:crash_keys` (the crash
  attachments in `payload` plus `dump_key`, `key_expr/1`).
  """
  @spec delete_objects([{String.t(), String.t() | :crash_keys}], [Subject.t()], keyword()) ::
          :ok | {:error, Error.t()}
  def delete_objects([], _subjects, _opts), do: :ok
  def delete_objects(_objects, [], _opts), do: :ok

  def delete_objects(objects, subjects, opts) do
    s = Subject.union(subjects)

    with {:ok, keys} <- object_keys(objects, s, opts) do
      case Enum.reject(keys, &(Ket.Storage.delete(&1) in [:ok, {:error, :invalid_key}])) do
        [] -> :ok
        failed -> {:error, Error.new(:unavailable, "#{length(failed)} objects not deleted")}
      end
    end
  end

  @doc "Adds the objects of `subject` named by `objects` to `sink` as files under `objects/`. Returns how many."
  @spec export_objects(
          [{String.t(), String.t() | :crash_keys}],
          Subject.t(),
          ExportSink.t(),
          keyword()
        ) ::
          {:ok, non_neg_integer()} | {:error, Error.t()}
  def export_objects(objects, subject, sink, opts \\ []) do
    with {:ok, keys} <- object_keys(objects, subject, opts),
         do: ExportSink.add_objects(sink, keys)
  end

  @doc "The SQL of an object key expression of a store's `objects:` (a list of keys per row)."
  @spec key_expr(String.t() | :crash_keys) :: String.t()
  def key_expr(:crash_keys) do
    d = Ket.Analytics.dialect()
    d.list_concat(d.json_array_field("payload", "attachments", "key"), "[dump_key]")
  end

  def key_expr(expr) when is_binary(expr), do: expr

  defp object_keys(objects, subject, opts) do
    keys = fn {table, expr}, cond, params, acc ->
      join = Ket.Analytics.dialect().array_join(key_expr(expr), "k")
      sql = "SELECT DISTINCT k FROM #{table} #{join} WHERE #{cond} AND k != ''"
      with {:ok, rows} <- query(opts, sql, params), do: {:ok, acc ++ Enum.map(rows, &hd/1)}
    end

    with {:ok, all} <- fold(objects, &elem(&1, 0), subject, opts, [], keys),
         do: {:ok, Enum.uniq(all)}
  end

  # `{condition, params}` matching the set's ids in `table`'s subject columns, nil when the set has none of them
  defp where(table, %Subject{} = s, opts) do
    lists = %{
      u: Enum.flat_map(s.user_ids, &usr_uuid/1),
      d: s.device_ids,
      p: s.app_user_ids,
      a: s.anonymous_ids,
      x: s.app_user_ids ++ s.anonymous_ids
    }

    d = Ket.Analytics.dialect()

    clauses =
      for col <- columns(table),
          {param, type} <- [param(col)],
          lists[param] != [],
          do: d.in_list(col, "{#{param}:Array(#{type})}")

    if clauses == [] do
      nil
    else
      ts = if opts[:before] && @ts[table], do: [before_clause(@ts[table])], else: []
      cond = Enum.join(["env_id = {env:UUID}", "(#{Enum.join(clauses, " OR ")})" | ts], " AND ")

      params =
        lists
        |> Map.new(fn {k, v} -> {Atom.to_string(k), v} end)
        |> Map.merge(%{"env" => env_uuid(s.env_id), "before" => opts[:before] || 0})

      {cond, params}
    end
  end

  defp before_clause(col),
    do: "#{col} <= #{Ket.Analytics.dialect().from_unix_ms("{before:Int64}")}"

  defp param(col) do
    cond do
      p = @uuid_cols[col] -> {p, "UUID"}
      p = @string_cols[col] -> {p, "String"}
      true -> raise ArgumentError, "unknown ket:dsr subject column #{col}"
    end
  end

  defp usr_uuid(id) do
    case Ket.ID.decode(id, "usr") do
      {:ok, bin} -> [Ecto.UUID.cast!(bin)]
      :error -> []
    end
  end

  defp env_uuid(env_id) do
    {:ok, bin} = Ket.ID.decode(env_id, "env")
    Ecto.UUID.cast!(bin)
  end

  defp query(opts, sql, params) do
    case Ket.Analytics.query({sql, params}, conn: conn(opts)) do
      {:ok, %{rows: rows}} -> {:ok, rows}
      {:error, e} -> {:error, Error.ch_unavailable(__MODULE__, e)}
    end
  catch
    :exit, _ -> {:error, Error.new(:unavailable, "analytics store unavailable")}
  end

  defp error({:error, %Error{}} = e), do: e
  defp error(_), do: {:error, Error.new(:unavailable, "analytics store unavailable")}

  @doc false
  def conn(opts),
    do: opts[:conn] || Application.get_env(:ket, Ket.Compliance.DSR, [])[:conn] || :write
end
