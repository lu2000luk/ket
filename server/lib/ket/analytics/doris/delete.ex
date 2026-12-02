defmodule Ket.Analytics.Doris.Delete do
  @moduledoc """
  `DELETE` on Doris by table model (11 §4.4, §7.4), so DSR, retention and the Janitor call one backend function
  whatever the table:

    * Unique Key (merge-on-write, every Unique table of `priv/doris/migrations`): one `DELETE FROM t WHERE <any
      predicate>`.
    * Duplicate and Aggregate Key tables take only a conjunction of `column op literal` / `IN (…)` / `IS NULL`
      (Aggregate: on key columns only). A predicate of that shape is sent as one DELETE (`simple/2` also turns the
      dialect's `array_contains([…], c)` into `c IN (…)` and `from_second(n)` / `from_millisecond(n)` into datetime
      literals). Any other predicate is key-paged: `SELECT DISTINCT <identity> … LIMIT 10000`, then per page one
      `DELETE … WHERE k1 = … AND kn IN (…)` per distinct key prefix (`by_key/3`), until a page comes back short.
      The identity of an Aggregate row is its key (one row per key); of a Duplicate row its key plus every scalar
      column the predicate names, so every row with an equal identity also matches the predicate: nothing beyond
      the matched rows goes.
    * `ttl: true` (the Janitor) on a table whose TTL is a dynamic day partition (`dynamic_partition.enable`) is a
      no-op: Doris drops the partitions itself.
  """
  alias Ket.Analytics.Dialect.Doris, as: Dialect
  alias Ket.Analytics.{Error, Schema}

  @dir Path.expand("../../../../priv/doris/migrations", __DIR__)
  @files @dir |> Path.join("*.sql") |> Path.wildcard() |> Enum.sort()
  for f <- @files, do: @external_resource(f)

  # table => {model, key columns, TTL by dynamic partitions?}
  @tables (for file <- @files,
               chunk <-
                 file
                 |> File.read!()
                 |> String.split(~r/^CREATE TABLE IF NOT EXISTS \{database\}\./m)
                 |> tl(),
               [table] = Regex.run(~r/\A\w+/, chunk),
               [_, model, key] =
                 Regex.run(~r/^(UNIQUE|AGGREGATE|DUPLICATE) KEY \(([^)]*)\)/m, chunk),
               into: %{} do
             cols = for k <- String.split(key, ","), do: k |> String.trim() |> String.trim("`")

             model =
               %{"UNIQUE" => :unique, "AGGREGATE" => :aggregate, "DUPLICATE" => :duplicate}[model]

             {table, {model, cols, chunk =~ ~s("dynamic_partition.enable" = "true")}}
           end)

  @lit ~S/'(?:[^'\\]|\\.)*'|-?\d+(?:\.\d+)?|from_second\(-?\d+\)|from_millisecond\(-?\d+\)/
  @cmp Regex.compile!("\\A`?([A-Za-z_]\\w*)`?\\s*(=|!=|<>|<=|>=|<|>)\\s*(#{@lit})\\z", "s")
  @contains ~r/\Aarray_contains\(\[(.*)\],\s*`?([A-Za-z_]\w*)`?\)\z/s
  @null ~r/\A`?([A-Za-z_]\w*)`?\s+IS\s+(NOT\s+)?NULL\z/i
  @list Regex.compile!("\\A(?:#{@lit})(?:\\s*,\\s*(?:#{@lit}))*\\z", "s")
  @page 10_000

  @doc "`{model, key columns, partition TTL?}` of a Doris table (unknown tables count as Unique)."
  @spec table(String.t()) :: {:unique | :aggregate | :duplicate, [String.t()], boolean}
  def table(name), do: Map.get(@tables, name, {:unique, [], false})

  @doc """
  Deletes the rows of `table` matching `pred` (rendered SQL: no placeholders left). `q` runs one statement on the
  write connection. Options: `:ttl` (a Janitor delete), `:page` (key page size, default 10,000).
  """
  @spec run(String.t(), String.t(), keyword, (String.t() -> {:ok, map} | {:error, term})) ::
          :ok | {:error, term}
  def run(table, pred, opts, q) do
    name = table |> String.split(".") |> List.last()
    {model, key, partitioned} = table(name)

    cond do
      opts[:ttl] && partitioned ->
        :ok

      model == :unique ->
        ok(q.("DELETE FROM #{table} WHERE #{pred}"))

      true ->
        restricted(table, {name, model, key}, pred, Keyword.get(opts, :page, @page), q)
    end
  end

  # a Duplicate or Aggregate table: one plain DELETE, nothing (an empty IN), or key pages
  defp restricted(table, {name, model, key}, pred, page, q) do
    case simple(pred, if(model == :aggregate, do: key, else: :any)) do
      {:ok, where} -> ok(q.("DELETE FROM #{table} WHERE #{where}"))
      :never -> :ok
      :error -> paged(table, identity(name, model, key, pred), pred, page, q)
    end
  end

  # shortcut: the predicate is evaluated by the SELECT only (Doris takes no predicate on an Aggregate key DELETE), so a
  # key whose aggregate turns ineligible between the SELECT and its DELETE (a retention sweep) still goes; ClickHouse
  # does it in one statement. Upgrade if Doris gains predicate deletes on Aggregate tables.
  defp paged(table, ident, pred, page, q, prev \\ nil) do
    cols = Enum.map_join(ident, ", ", &Dialect.quote_ident/1)

    with {:ok, %{rows: rows}} <-
           q.("SELECT DISTINCT #{cols} FROM #{table} WHERE #{pred} LIMIT #{page}"),
         seen = Enum.sort(rows),
         :ok <- progress(table, seen, prev),
         :ok <- each(by_key(table, ident, rows), q) do
      if length(rows) < page, do: :ok, else: paged(table, ident, pred, page, q, seen)
    end
  end

  # a full page equal to the last one: the DELETEs removed nothing (an identity value that does not round-trip)
  defp progress(table, seen, seen),
    do:
      {:error,
       %Error{kind: :failed, message: "key-paged delete on #{table} made no progress; stopped"}}

  defp progress(_table, _seen, _prev), do: :ok

  defp each(stmts, q) do
    Enum.reduce_while(stmts, :ok, fn sql, :ok ->
      case ok(q.(sql)) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp ok({:ok, _}), do: :ok
  defp ok(error), do: error

  @doc """
  The DELETE statements for the identity rows `rows` (values in `ident` order): one per distinct prefix (every
  column but the last), the last column as an `IN` list (NULLs as their own `IS NULL` statement).
  """
  @spec by_key(String.t(), [String.t()], [list]) :: [String.t()]
  def by_key(table, ident, rows) do
    {prefix, [last]} = Enum.split(ident, -1)

    rows
    |> Enum.group_by(&Enum.drop(&1, -1), &List.last/1)
    |> Enum.sort()
    |> Enum.flat_map(fn {values, lasts} ->
      base = Enum.zip_with(prefix, values, &eq/2)
      {nils, vals} = lasts |> Enum.uniq() |> Enum.split_with(&is_nil/1)
      q = Dialect.quote_ident(last)

      ins =
        if vals == [], do: [], else: [base ++ ["#{q} IN (#{Enum.map_join(vals, ", ", &lit/1)})"]]

      null = if nils == [], do: [], else: [base ++ ["#{q} IS NULL"]]

      for conds <- ins ++ null, do: "DELETE FROM #{table} WHERE #{Enum.join(conds, " AND ")}"
    end)
  end

  defp eq(col, nil), do: "#{Dialect.quote_ident(col)} IS NULL"
  defp eq(col, v), do: "#{Dialect.quote_ident(col)} = #{lit(v)}"

  defp lit(v), do: Dialect.value(v, "")

  # an Aggregate row is its key; a Duplicate row its key and the scalar columns the predicate names, `ts` last
  # (the most distinct column takes the IN list)
  defp identity(_name, :aggregate, key, _pred), do: key

  defp identity(name, :duplicate, key, pred) do
    words =
      ~r/'(?:[^'\\]|\\.)*'/
      |> Regex.replace(pred, "''")
      |> then(&Regex.scan(~r/[A-Za-z_]\w*/, &1))
      |> List.flatten()
      |> MapSet.new()

    refs =
      case Schema.table(name) do
        nil ->
          []

        _ ->
          for {c, t} <- Enum.zip(Schema.columns(name), Schema.types(name)),
              MapSet.member?(words, c),
              not (t =~ ~r/\A(Nullable\()?(JSON|Array|Map|Tuple)/),
              do: c
      end

    {ts, rest} = key |> Kernel.++(refs) |> Enum.uniq() |> Enum.split_with(&(&1 == "ts"))
    rest ++ ts
  end

  @doc """
  `{:ok, where}` when `pred` is a conjunction a Doris DELETE takes on this table (`allowed`: the key columns, or
  `:any`), rewritten to plain literals; `:never` when a conjunct is an empty `IN`; else `:error`.
  """
  @spec simple(String.t(), [String.t()] | :any) :: {:ok, String.t()} | :never | :error
  def simple(pred, allowed) do
    pred
    |> conjuncts()
    |> Enum.reduce_while({:ok, []}, fn c, {:ok, acc} ->
      case conjunct(c, allowed) do
        {:ok, sql} -> {:cont, {:ok, [sql | acc]}}
        other -> {:halt, other}
      end
    end)
    |> case do
      {:ok, parts} -> {:ok, parts |> Enum.reverse() |> Enum.join(" AND ")}
      other -> other
    end
  end

  defp conjunct(c, allowed) do
    cond do
      m = Regex.run(@cmp, c) ->
        [_, col, op, v] = m
        allowed(col, allowed, "#{Dialect.quote_ident(col)} #{op} #{fold(v)}")

      m = Regex.run(@contains, c) ->
        [_, items, col] = m
        in_list(String.trim(items), col, allowed)

      m = Regex.run(@null, c) ->
        [_, col | not_] = m
        neg = if not_ != [] and hd(not_) != "", do: "NOT ", else: ""
        allowed(col, allowed, "#{Dialect.quote_ident(col)} IS #{neg}NULL")

      true ->
        :error
    end
  end

  defp in_list("", _col, _allowed), do: :never

  defp in_list(items, col, allowed) do
    if items =~ @list,
      do: allowed(col, allowed, "#{Dialect.quote_ident(col)} IN (#{items})"),
      else: :error
  end

  defp allowed(_col, :any, sql), do: {:ok, sql}
  defp allowed(col, key, sql), do: if(col in key, do: {:ok, sql}, else: :error)

  defp fold("from_second(" <> n),
    do:
      lit(DateTime.to_naive(DateTime.from_unix!(String.to_integer(String.trim_trailing(n, ")")))))

  defp fold("from_millisecond(" <> n) do
    ms = String.to_integer(String.trim_trailing(n, ")"))
    lit(DateTime.to_naive(DateTime.from_unix!(ms, :millisecond)))
  end

  defp fold(v), do: v

  # the top-level AND operands, a fully parenthesized operand opened up
  defp conjuncts(pred) do
    pred
    |> String.trim()
    |> split_and(0, false, [], [])
    |> Enum.flat_map(fn c ->
      c = String.trim(c)
      if wrapped?(c), do: conjuncts(binary_part(c, 1, byte_size(c) - 2)), else: [c]
    end)
  end

  defp split_and(<<>>, _d, _q, cur, acc), do: Enum.reverse([part(cur) | acc])

  defp split_and(<<?\\, c, rest::binary>>, d, true, cur, acc),
    do: split_and(rest, d, true, [c, ?\\ | cur], acc)

  defp split_and(<<?', rest::binary>>, d, q, cur, acc),
    do: split_and(rest, d, not q, [?' | cur], acc)

  defp split_and(<<?(, rest::binary>>, d, false, cur, acc),
    do: split_and(rest, d + 1, false, [?( | cur], acc)

  defp split_and(<<?), rest::binary>>, d, false, cur, acc),
    do: split_and(rest, d - 1, false, [?) | cur], acc)

  defp split_and(<<c, rest::binary>> = s, 0, false, cur, acc) when c in [?\s, ?\n, ?\t, ?\r] do
    case Regex.run(~r/\A\s+AND\s+/i, s) do
      [m] ->
        split_and(binary_part(s, byte_size(m), byte_size(s) - byte_size(m)), 0, false, [], [
          part(cur) | acc
        ])

      nil ->
        split_and(rest, 0, false, [c | cur], acc)
    end
  end

  defp split_and(<<c, rest::binary>>, d, q, cur, acc), do: split_and(rest, d, q, [c | cur], acc)

  defp part(cur), do: cur |> Enum.reverse() |> IO.iodata_to_binary()

  # "(…)" whose first parenthesis closes at the last character
  defp wrapped?("(" <> rest), do: closes_last?(rest, 1, false)
  defp wrapped?(_), do: false

  defp closes_last?(")", 1, false), do: true
  defp closes_last?(<<>>, _d, _q), do: false
  defp closes_last?(<<?\\, _, r::binary>>, d, true), do: closes_last?(r, d, true)
  defp closes_last?(<<?', r::binary>>, d, q), do: closes_last?(r, d, not q)
  defp closes_last?(<<?(, r::binary>>, d, false), do: closes_last?(r, d + 1, false)
  defp closes_last?(<<?), _::binary>>, 1, false), do: false
  defp closes_last?(<<?), r::binary>>, d, false), do: closes_last?(r, d - 1, false)
  defp closes_last?(<<_, r::binary>>, d, q), do: closes_last?(r, d, q)
end
