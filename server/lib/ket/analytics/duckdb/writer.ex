defmodule Ket.Analytics.DuckDB.Writer do
  @moduledoc """
  The DuckDB write path (11 §4.4, §7.2), run on the owner's writer connection:

      BEGIN
        token already in ket_insert_tokens -> ROLLBACK, :ok          (a replayed batch is a no-op)
        appender -> TEMP ket_stage (VARCHAR columns)                  (the rows as text, `Values`)
        TEMP ket_batch = every table column, cast to its type, or its default
        INSERT INTO <table> SELECT ... FROM ket_batch                 (by the table's `Layout` kind)
        per rollup of <table>: its SELECT over ket_batch, merged into the target by key
        INSERT INTO ket_insert_tokens
      COMMIT

  A value that does not cast fails the transaction with a `:rejected` error, so the batcher's bisection finds the
  row. Keyed tables are written with `ON CONFLICT DO UPDATE`; a batch is first reduced to one row per key (the
  newest version or the last row for `:versioned` / `:replace`, the merged aggregates for `:merge`), as one
  `INSERT` must not hit a key twice.
  """

  alias Ket.Analytics.DuckDB.{Conn, Layout}
  alias Ket.Analytics.{Error, Rollups, Schema}

  @layouts Map.new(Schema.tables(), fn t -> {t, Layout.layout(Schema.table(t))} end)

  @doc "The layout of `table` (a bare or `db.`-qualified name)."
  @spec layout(String.t() | atom) :: Layout.t()
  def layout(table) do
    name = bare(table)
    Map.get(@layouts, name) || raise ArgumentError, "unknown analytics table #{name}"
  end

  @doc "`table` without a database prefix."
  @spec bare(String.t() | atom) :: String.t()
  def bare(table), do: table |> to_string() |> String.split(".") |> List.last()

  @doc "Inserts staged text rows (in `columns` order) into `table`, with its rollups, once per `token`."
  @spec insert(reference, String.t(), [String.t()], [list], String.t() | nil) ::
          :ok | {:error, Error.t()}
  def insert(_conn, _table, _columns, [], _token), do: :ok

  def insert(conn, table, columns, rows, token) do
    lay = layout(table)

    transaction(conn, token, fn ->
      cols = Enum.map_join(columns, ", ", &(q(&1) <> " VARCHAR"))
      Conn.exec!(conn, "CREATE OR REPLACE TEMP TABLE ket_stage (#{cols})")
      append!(conn, "ket_stage", hex_binary(rows, lay, columns))
      write!(conn, lay, columns, "ket_stage", :text)
      Conn.exec!(conn, "DROP TABLE IF EXISTS temp.ket_stage")
    end)
  end

  # bytes of a String column stored as BLOB go through the VARCHAR stage as hex (`Layout.cast/3` unhexes them)
  defp hex_binary(rows, lay, columns) do
    by_name = Map.new(lay.columns, &{&1.name, &1})
    hex? = Enum.map(columns, &Layout.binary?(by_name[&1]))

    if Enum.any?(hex?),
      do: Enum.map(rows, &hex_row(&1, hex?)),
      else: rows
  end

  defp hex_row(row, hex?) do
    Enum.zip_with(row, hex?, fn
      v, true when is_binary(v) -> Base.encode16(v)
      v, _ -> v
    end)
  end

  @doc "`INSERT INTO table SELECT ...`: the select's columns are `columns` by position."
  @spec insert_select(reference, String.t(), [String.t()], {String.t(), map}, String.t() | nil) ::
          :ok | {:error, Error.t()}
  def insert_select(conn, table, columns, {sql, params}, token) do
    lay = layout(table)

    transaction(conn, token, fn ->
      by_name = Map.new(lay.columns, &{&1.name, &1})
      typed = Enum.map_join(columns, ", ", &(q(&1) <> " " <> Map.fetch!(by_name, &1).type))
      Conn.exec!(conn, "CREATE OR REPLACE TEMP TABLE ket_sel (#{typed})")
      Conn.exec!(conn, "INSERT INTO temp.ket_sel SELECT * FROM (#{sql})", params)
      write!(conn, lay, columns, "ket_sel", :typed)
      Conn.exec!(conn, "DROP TABLE IF EXISTS temp.ket_sel")
    end)
  end

  defp transaction(conn, token, fun) do
    Conn.exec!(conn, "BEGIN TRANSACTION")

    try do
      if token != nil and seen?(conn, token) do
        Conn.exec!(conn, "ROLLBACK")
      else
        fun.()

        if token,
          do:
            Conn.exec!(
              conn,
              "INSERT INTO ket_insert_tokens VALUES ($1, CAST(current_timestamp AS TIMESTAMP))",
              [
                token
              ]
            )

        Conn.exec!(conn, "COMMIT")
      end

      :ok
    rescue
      e in Error ->
        Duckdbex.query(conn, "ROLLBACK")
        {:error, e}
    end
  end

  defp seen?(conn, token) do
    %{rows: rows} = Conn.exec!(conn, "SELECT 1 FROM ket_insert_tokens WHERE token = $1", [token])
    rows != []
  end

  defp append!(conn, table, rows) do
    case Duckdbex.appender(conn, table) do
      {:ok, ap} ->
        # released here, so a failed appender never flushes into a later statement on this connection
        try do
          with :ok <- Duckdbex.appender_add_rows(ap, rows),
               :ok <- Duckdbex.appender_close(ap),
               do: :ok,
               else: ({:error, msg} -> raise Conn.error(msg, :write))
        after
          Duckdbex.release(ap)
        end

      {:error, msg} ->
        raise Conn.error(msg, :write)
    end
  end

  # the staged rows into the table, then the table's rollups over the same rows
  defp write!(conn, lay, columns, from, mode) do
    batch!(conn, lay, columns, from, mode, "ket_batch")
    apply!(conn, lay, "ket_batch")

    for spec <- Rollups.for_source(lay.name) do
      Conn.exec!(
        conn,
        "CREATE OR REPLACE TEMP TABLE ket_rollup AS " <> Rollups.select(spec, "temp.ket_batch")
      )

      %{columns: out} = Conn.exec!(conn, "SELECT * FROM temp.ket_rollup LIMIT 0")
      target = layout(spec.target)
      batch!(conn, target, out, "ket_rollup", :typed, "ket_rbatch")
      apply!(conn, target, "ket_rbatch")
      Conn.exec!(conn, "DROP TABLE IF EXISTS temp.ket_rollup")
      Conn.exec!(conn, "DROP TABLE IF EXISTS temp.ket_rbatch")
    end

    Conn.exec!(conn, "DROP TABLE IF EXISTS temp.ket_batch")
  end

  # every layout column: the given ones cast to their type, the others their default
  defp batch!(conn, lay, columns, from, mode, into) do
    given = MapSet.new(columns)

    case columns -- Enum.map(lay.columns, & &1.name) do
      [] ->
        :ok

      unknown ->
        raise %Error{
          kind: :failed,
          message: "#{lay.name} has no columns #{Enum.join(unknown, ", ")}"
        }
    end

    exprs =
      Enum.map_join(lay.columns, ", ", fn c ->
        expr =
          if MapSet.member?(given, c.name),
            do: Layout.cast(c, q(c.name), mode),
            else: Layout.default_sql(c)

        expr <> " AS " <> q(c.name)
      end)

    Conn.exec!(conn, "CREATE OR REPLACE TEMP TABLE #{into} AS SELECT #{exprs} FROM temp.#{from}")
  end

  defp apply!(conn, %{kind: :append} = lay, from) do
    list = col_list(lay)
    Conn.exec!(conn, "INSERT INTO #{q(lay.name)} (#{list}) SELECT #{list} FROM temp.#{from}")
  end

  defp apply!(conn, %{kind: kind} = lay, from) when kind in [:replace, :versioned] do
    list = col_list(lay)
    pk = Enum.map_join(lay.pk, ", ", &q/1)
    newest = if kind == :versioned, do: "#{q(lay.version)} DESC, rowid DESC", else: "rowid DESC"

    where =
      if kind == :versioned,
        do: " WHERE excluded.#{q(lay.version)} >= #{q(lay.name)}.#{q(lay.version)}",
        else: ""

    Conn.exec!(conn, """
    INSERT INTO #{q(lay.name)} (#{list})
    SELECT #{list} FROM (SELECT *, row_number() OVER (PARTITION BY #{pk} ORDER BY #{newest}) AS ket_rn
      FROM temp.#{from}) WHERE ket_rn = 1
    ON CONFLICT (#{pk}) #{update(lay, &"#{q(&1.name)} = excluded.#{q(&1.name)}")}#{where}
    """)
  end

  defp apply!(conn, %{kind: :merge} = lay, from) do
    pk = Enum.map_join(lay.pk, ", ", &q/1)
    by_name = Map.new(lay.columns, &{&1.name, &1})

    aggs =
      Enum.map_join(lay.columns, ", ", fn c ->
        if c.name in lay.pk, do: q(c.name), else: batch_agg(c, by_name) <> " AS " <> q(c.name)
      end)

    Conn.exec!(conn, """
    INSERT INTO #{q(lay.name)} (#{col_list(lay)})
    SELECT #{aggs} FROM temp.#{from} GROUP BY #{pk}
    ON CONFLICT (#{pk}) #{update(lay, &merge_set(&1, lay.name, by_name))}
    """)
  end

  defp col_list(lay), do: Enum.map_join(lay.columns, ", ", &q(&1.name))

  defp update(lay, set) do
    case Enum.reject(lay.columns, &(&1.name in lay.pk)) do
      [] -> "DO NOTHING"
      cols -> "DO UPDATE SET " <> Enum.map_join(cols, ", ", set)
    end
  end

  # the batch's own aggregate of a merge column (rows of one key within the batch)
  defp batch_agg(%{name: n} = c, by_name) do
    case merge_of(c, by_name) do
      :sum -> "sum(#{q(n)})"
      :min -> "min(#{q(n)})"
      :max -> "max(#{q(n)})"
      :arg_max -> "arg_max(#{q(n)}, #{q(n <> "__k")})"
      :arg_min -> "arg_min(#{q(n)}, #{q(n <> "__k")})"
      _any -> "any_value(#{q(n)})"
    end
  end

  # the upsert of a merge column: the stored row `t`, the batch's row `excluded`
  defp merge_set(%{name: n} = c, table, by_name) do
    t = "#{q(table)}.#{q(n)}"
    x = "excluded.#{q(n)}"

    case merge_of(c, by_name) do
      :sum ->
        "#{q(n)} = #{t} + #{x}"

      :min ->
        "#{q(n)} = least(#{t}, #{x})"

      :max ->
        "#{q(n)} = greatest(#{t}, #{x})"

      :arg_max ->
        "#{q(n)} = CASE WHEN excluded.#{q(n <> "__k")} > #{q(table)}.#{q(n <> "__k")} THEN #{x} ELSE #{t} END"

      :arg_min ->
        "#{q(n)} = CASE WHEN excluded.#{q(n <> "__k")} < #{q(table)}.#{q(n <> "__k")} THEN #{x} ELSE #{t} END"

      _any ->
        "#{q(n)} = coalesce(#{t}, #{x})"
    end
  end

  # an argMax/argMin key column merges like max/min
  defp merge_of(%{extra: true, name: n, merge: m}, by_name) do
    if String.ends_with?(n, "__k") do
      case by_name[String.replace_suffix(n, "__k", "")].merge do
        :arg_max -> :max
        :arg_min -> :min
      end
    else
      m
    end
  end

  defp merge_of(%{merge: m}, _), do: m

  @doc "A double-quoted DuckDB identifier."
  @spec q(String.t()) :: String.t()
  def q(name), do: ~s(") <> String.replace(to_string(name), ~s("), ~s("")) <> ~s(")
end
