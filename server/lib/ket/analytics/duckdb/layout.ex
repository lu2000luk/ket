defmodule Ket.Analytics.DuckDB.Layout do
  @moduledoc """
  How a ClickHouse table spec (`Ket.Analytics.Schema`) is stored in DuckDB (11 §4.1, §4.2, §7.2). Pure functions
  over the spec, so the writer, the Janitor and the migration generator agree on one layout:

    * `kind` from the engine: `MergeTree` and versionless `ReplacingMergeTree` are `:append` (no key: an insert
      token makes a replayed batch exact, 11 §4.4), except the two tables Ket re-writes by key (`release_sessions`,
      `crash_occurrences`): `:replace` (`INSERT OR REPLACE` on the CH key). `ReplacingMergeTree(version, ...)` is
      `:versioned` (upsert where the new version is not older). `AggregatingMergeTree` / `SummingMergeTree` are
      `:merge`: one row per key, merged by `ON CONFLICT DO UPDATE` expressions.
    * `pk`: the bare column names of the CH `ORDER BY` (expressions such as `toDate(ts)` are dropped: the uuid or
      session id they precede keeps the key unique); a `:merge` table adds every `uniq` column ("exploded rollup",
      11 §7.2: reads use `count(DISTINCT c)`).
    * per column the DuckDB type (11 §4.2), the zero default ClickHouse gives a non-Nullable column, and the merge
      kind (`:sum`, `:min`, `:max`, `:any`, `:arg_max`, `:arg_min`, `:uniq`). An `argMax`/`argMin` state is the
      column plus its key `c__k`; a `uniq` state is the value itself (in the key) plus `c__seed` (counts migrated
      from a sketch, 11 §7.3). Extra columns follow their column, so the CH columns keep their order.

  A `uniqIf` value that does not match is stored as `sentinel/0` (the max UUID, never a v4/v7 id): a key column
  cannot be NULL, and `Ket.Analytics.Dialect.DuckDB.merge(:uniq, c)` filters it out.
  """

  @sentinel "ffffffff-ffff-ffff-ffff-ffffffffffff"
  @zero_uuid "00000000-0000-0000-0000-000000000000"
  # versionless ReplacingMergeTree tables Ket rewrites by key (regroup, SDK session retries, feedback triage, KRM
  # batches resent after an outage)
  @replace ~w(release_sessions crash_occurrences feedback krm_samples edge_http_logs)
  # ClickHouse String columns that hold compressed bytes: BLOB here (a VARCHAR rejects non-UTF-8), staged as hex
  @binary %{"ai_bodies" => ~w(request response), "crash_occurrences" => ~w(payload)}

  @type column :: %{
          name: String.t(),
          ch_type: String.t(),
          type: String.t(),
          default: String.t() | nil,
          merge: nil | :sum | :min | :max | :any | :arg_max | :arg_min | :uniq,
          extra: boolean
        }
  @type t :: %{
          name: String.t(),
          kind: :append | :replace | :versioned | :merge,
          pk: [String.t()],
          version: String.t() | nil,
          columns: [column]
        }

  @doc "The stored value of a `uniqIf` that did not match."
  @spec sentinel() :: String.t()
  def sentinel, do: @sentinel

  @doc "The layout of one `Ket.Analytics.Schema` table spec."
  @spec layout(map) :: t
  def layout(%{name: name, engine: engine} = spec) do
    merge? = engine in ["AggregatingMergeTree", "SummingMergeTree"]
    sum_cols = sum_columns(spec)
    cols = spec.columns |> Enum.flat_map(&columns(&1, merge?, sum_cols)) |> blobs(name)

    uniq = for c <- cols, c.merge == :uniq, do: c.name
    names = MapSet.new(spec.columns, & &1.name)
    key = key_columns(spec.order_by, names)

    {kind, version} = kind(name, engine, spec.engine_args)
    pk = if kind == :append, do: [], else: key ++ (uniq -- key)

    cols =
      Enum.map(cols, &if(&1.name in pk and &1.merge != :uniq, do: %{&1 | merge: nil}, else: &1))

    cols =
      if merge?,
        do:
          Enum.map(
            cols,
            &if(&1.merge == nil and not &1.extra and &1.name not in pk,
              do: plain(&1, sum_cols),
              else: &1
            )
          ),
        else: cols

    %{name: name, kind: kind, pk: pk, version: version, columns: cols}
  end

  defp kind(name, "ReplacingMergeTree", nil),
    do: if(name in @replace, do: {:replace, nil}, else: {:append, nil})

  defp kind(_name, "ReplacingMergeTree", args),
    do: {:versioned, args |> String.split(",") |> hd() |> String.trim()}

  defp kind(_name, engine, _) when engine in ["AggregatingMergeTree", "SummingMergeTree"],
    do: {:merge, nil}

  defp kind(_name, _engine, _), do: {:append, nil}

  # SummingMergeTree(cols) sums the listed columns; without a list, every numeric non-key column
  defp sum_columns(%{engine: "SummingMergeTree", engine_args: args}) when is_binary(args),
    do: args |> String.split(",") |> Enum.map(&String.trim/1)

  defp sum_columns(%{engine: "SummingMergeTree"}), do: :numeric
  defp sum_columns(_), do: []

  # a plain non-key column of a merge table: summed (SummingMergeTree) or any value (AggregatingMergeTree)
  defp plain(c, sum_cols) do
    numeric? = c.ch_type =~ ~r/^U?Int|^Float/

    if (sum_cols == :numeric and numeric?) or (is_list(sum_cols) and c.name in sum_cols),
      do: %{c | merge: :sum},
      else: %{c | merge: :any}
  end

  defp key_columns(nil, _), do: []

  defp key_columns(order_by, names) do
    order_by
    |> String.trim()
    |> String.trim_leading("(")
    |> String.trim_trailing(")")
    |> split_top()
    |> Enum.filter(&MapSet.member?(names, &1))
  end

  defp columns(%{kind: kind}, _, _) when kind != :plain, do: []

  defp columns(%{name: n, type: t, default: d}, merge?, sum_cols) do
    case agg(t) do
      {:simple, f, inner} ->
        [col(n, t, inner, d, simple(f))]

      {:state, f, types} ->
        state_columns(n, t, f, types)

      nil ->
        merge = if merge? and is_list(sum_cols) and n in sum_cols, do: :sum
        [col(n, t, t, d, merge)]
    end
  end

  # an argMax/argMin state is the value and its key; a uniq state the value (exploded) and its seed count
  defp state_columns(n, t, f, [inner, k | _]) when f in ~w(argMax argMaxIf argMin argMinIf) do
    {merge, inf} =
      if f in ~w(argMax argMaxIf), do: {:arg_max, "'-infinity'"}, else: {:arg_min, "'infinity'"}

    [col(n, t, inner, nil, merge), %{col(n <> "__k", k, k, nil, nil) | default: inf, extra: true}]
  end

  defp state_columns(n, t, "uniq", [inner]),
    do: [
      col(n, t, inner, nil, :uniq),
      %{col(n <> "__seed", "UInt64", "UInt64", nil, :sum) | extra: true}
    ]

  defp simple("sum"), do: :sum
  defp simple("min"), do: :min
  defp simple("max"), do: :max
  defp simple("any"), do: :any

  defp col(name, ch_type, inner, ch_default, merge) do
    type = type(inner)

    %{
      name: name,
      ch_type: ch_type,
      type: type,
      default: default(inner, type, ch_default),
      merge: merge,
      extra: false
    }
  end

  defp agg(t) do
    case Regex.run(~r/\A(Simple)?AggregateFunction\((.*)\)\z/s, t) do
      [_, "Simple", args] ->
        [f, inner] = split_top(args)
        {:simple, f, inner}

      [_, "", args] ->
        [f | types] = split_top(args)
        {:state, f, types}

      nil ->
        nil
    end
  end

  @doc "The DuckDB type of a ClickHouse type (11 §4.2)."
  @spec type(String.t()) :: String.t()
  def type(t) do
    case Regex.run(~r/\A(\w+)(?:\((.*)\))?\z/s, String.trim(t)) do
      [_, name, args] -> wrapped_type(name, args)
      [_, name] -> scalar(name)
      _ -> raise ArgumentError, "no DuckDB type for ClickHouse #{t}"
    end
  end

  defp wrapped_type(w, inner) when w in ["Nullable", "LowCardinality"], do: type(inner)

  defp wrapped_type("SimpleAggregateFunction", args),
    do: args |> split_top() |> List.last() |> type()

  defp wrapped_type("Array", inner), do: type(inner) <> "[]"

  defp wrapped_type("Map", args),
    do: "MAP(" <> Enum.map_join(split_top(args), ", ", &type/1) <> ")"

  defp wrapped_type(enum, args) when enum in ["Enum8", "Enum16"],
    do: "ENUM(" <> Enum.join(enum_names(args), ", ") <> ")"

  defp wrapped_type("FixedString", _), do: "BLOB"
  defp wrapped_type("Decimal", args), do: "DECIMAL(" <> args <> ")"
  defp wrapped_type(name, _), do: scalar(name)

  @scalars %{
    "UUID" => "UUID",
    "String" => "VARCHAR",
    "JSON" => "JSON",
    "DateTime" => "TIMESTAMP",
    "DateTime64" => "TIMESTAMP",
    "Date" => "DATE",
    "Date32" => "DATE",
    "IPv6" => "VARCHAR",
    "IPv4" => "VARCHAR",
    "Bool" => "BOOLEAN",
    "UInt8" => "UTINYINT",
    "UInt16" => "USMALLINT",
    "UInt32" => "UINTEGER",
    "UInt64" => "UBIGINT",
    "Int8" => "TINYINT",
    "Int16" => "SMALLINT",
    "Int32" => "INTEGER",
    "Int64" => "BIGINT",
    "Float32" => "FLOAT",
    "Float64" => "DOUBLE"
  }

  defp scalar(name),
    do: Map.get(@scalars, name) || raise(ArgumentError, "no DuckDB type for ClickHouse #{name}")

  # the enum's names ordered by value, so DuckDB's ordinal order is ClickHouse's numeric order
  @doc false
  def enum_names(args) do
    args
    |> split_top()
    |> Enum.map(fn pair ->
      [_, name, v] = Regex.run(~r/\A('(?:[^'\\]|\\.)*')\s*=\s*(-?\d+)\z/, String.trim(pair))
      {String.to_integer(v), name}
    end)
    |> Enum.sort()
    |> Enum.map(&elem(&1, 1))
  end

  @doc "`%{value => name}` of an `Enum8(...)` type."
  @spec enum_map(String.t()) :: %{integer => String.t()}
  def enum_map(args) do
    for pair <- split_top(args), into: %{} do
      [_, name, v] = Regex.run(~r/\A'((?:[^'\\]|\\.)*)'\s*=\s*(-?\d+)\z/, String.trim(pair))
      {String.to_integer(v), name}
    end
  end

  # the zero value ClickHouse stores for a non-Nullable column (or its DEFAULT literal); nil: no default
  defp default(inner, type, ch_default) do
    cond do
      String.starts_with?(String.trim(inner), "Nullable(") -> nil
      ch_default != nil -> ch_literal(ch_default)
      true -> zero(type)
    end
  end

  defp ch_literal(d) do
    case Regex.run(~r/\Ato\w+\(('.*')\)\z/, d) do
      [_, lit] -> lit
      nil -> d
    end
  end

  defp zero("UUID"), do: "'#{@zero_uuid}'"
  defp zero("VARCHAR"), do: "''"
  defp zero("JSON"), do: "'{}'"
  defp zero("TIMESTAMP"), do: "'1970-01-01 00:00:00'"
  defp zero("DATE"), do: "'1970-01-01'"
  defp zero("BOOLEAN"), do: "false"
  defp zero("BLOB"), do: nil
  defp zero("MAP" <> _), do: "MAP {}"
  defp zero("ENUM(" <> rest), do: rest |> String.trim_trailing(")") |> split_top() |> hd()

  defp zero(t) do
    if String.ends_with?(t, "[]"), do: "[]", else: "0"
  end

  defp blobs(cols, table) do
    binary = Map.get(@binary, table, [])
    Enum.map(cols, &if(&1.name in binary, do: %{&1 | type: "BLOB"}, else: &1))
  end

  @doc "Whether column `c` is a ClickHouse `String` stored as BLOB (its staged text is the hex of the bytes)."
  @spec binary?(column | nil) :: boolean
  def binary?(%{type: "BLOB", ch_type: ch}), do: not String.contains?(ch, "FixedString")
  def binary?(_), do: false

  @doc "Columns of the layout that hold ClickHouse columns (no `__k` / `__seed`)."
  @spec ch_columns(t) :: [String.t()]
  def ch_columns(%{columns: cols}), do: for(c <- cols, not c.extra, do: c.name)

  @doc """
  The SQL expression that turns column `c` of a staging row into the stored type: `:text` (the VARCHAR staging
  table the appender fills; lists and maps arrive as JSON, `FixedString` as hex) or `:typed` (a select).
  """
  @spec cast(column, String.t(), :text | :typed) :: String.t()
  def cast(%{type: "BLOB"}, ref, :text), do: "from_hex(#{ref})"

  # writers may send an enum as its ClickHouse value (`Int8`, as on the RowBinary wire) or as its name
  def cast(%{type: "ENUM(" <> _ = t, ch_type: ch}, ref, :text) do
    [_, args] = Regex.run(~r/Enum(?:8|16)\((.*)\)/s, ch)
    whens = Enum.map_join(enum_map(args), " ", fn {v, n} -> "WHEN '#{v}' THEN '#{n}'" end)
    "CAST(CASE #{ref} #{whens} ELSE #{ref} END AS #{t})"
  end

  def cast(%{type: t}, ref, :text) do
    if String.ends_with?(t, "[]") or String.starts_with?(t, "MAP("),
      do: "CAST(CAST(#{ref} AS JSON) AS #{t})",
      else: "CAST(#{ref} AS #{t})"
  end

  def cast(%{type: t}, ref, :typed), do: "CAST(#{ref} AS #{t})"

  @doc "The default expression of column `c` (`NULL` when it has none)."
  @spec default_sql(column) :: String.t()
  def default_sql(%{default: nil, type: t}), do: "CAST(NULL AS #{t})"
  def default_sql(%{default: d, type: t}), do: "CAST(#{d} AS #{t})"

  @doc "The `CREATE TABLE` statement of a layout (`{database}` is the migration template variable)."
  @spec ddl(t) :: String.t()
  def ddl(%{name: name, columns: cols, pk: pk}) do
    width = cols |> Enum.map(&String.length(&1.name)) |> Enum.max()

    lines =
      for c <- cols do
        d = if c.default, do: " DEFAULT " <> c.default, else: ""
        "  " <> String.pad_trailing(~s("#{c.name}"), width + 2) <> " " <> c.type <> d
      end

    lines =
      if pk == [],
        do: lines,
        else: lines ++ ["  PRIMARY KEY (" <> Enum.map_join(pk, ", ", &~s("#{&1}")) <> ")"]

    "CREATE TABLE IF NOT EXISTS {database}.#{name}\n(\n" <> Enum.join(lines, ",\n") <> "\n)"
  end

  @doc """
  The DuckDB predicate a ClickHouse `TTL` expression expires rows by (`Ket.Analytics.Janitor`): the TTL rendered
  in DuckDB SQL, `<=` the `{now:DateTime64(3)}` parameter. Covers the functions Ket's TTLs use (`toDateTime`,
  `toDate`, `toDate32`, `toDateTime64` saturation, `toIntervalDay`, `toIntervalHour`, `least`, `if`, `INTERVAL n DAY|HOUR`).
  """
  @spec ttl_expired(String.t()) :: String.t()
  def ttl_expired(ttl),
    do: "CAST(#{ttl_sql(ttl)} AS TIMESTAMP) <= CAST({now:DateTime64(3)} AS TIMESTAMP)"

  # a scanner: each `f(args)` is rewritten by `call.(f, args)` (DuckDB's by default, Doris passes its own), every
  # other token is copied
  @doc false
  def ttl_sql(expr, call \\ &call/2), do: scan(String.trim(expr), [], call)

  defp scan("", acc, _call), do: acc |> Enum.reverse() |> IO.iodata_to_binary()

  defp scan(s, acc, call) do
    case Regex.run(~r/\A([A-Za-z_]\w*)\(/, s) do
      [m, f] ->
        {inner, tail} = group(binary_part(s, byte_size(m), byte_size(s) - byte_size(m)), 0, [])
        scan(tail, [call.(f, split_top(inner)) | acc], call)

      nil ->
        [tok] = Regex.run(~r/\A(?:'(?:[^'\\]|\\.)*'|\w+|.)/s, s)
        scan(binary_part(s, byte_size(tok), byte_size(s) - byte_size(tok)), [tok | acc], call)
    end
  end

  # the text up to the parenthesis that closes an open one, and the text after it
  defp group(<<?), rest::binary>>, 0, acc),
    do: {acc |> Enum.reverse() |> IO.iodata_to_binary(), rest}

  defp group(<<?), rest::binary>>, d, acc), do: group(rest, d - 1, [?) | acc])
  defp group(<<?(, rest::binary>>, d, acc), do: group(rest, d + 1, [?( | acc])
  defp group(<<c, rest::binary>>, d, acc), do: group(rest, d, [c | acc])

  defp call("toDateTime64", ["4294967295" | _]), do: "TIMESTAMP '2106-02-07 06:28:15'"
  defp call("toDate32", ["65535"]), do: "DATE '2149-06-06'"
  defp call("toDateTime", [x]), do: "CAST(#{ttl_sql(x)} AS TIMESTAMP)"
  defp call(f, [x]) when f in ["toDate", "toDate32"], do: "CAST(#{ttl_sql(x)} AS DATE)"
  defp call("toIntervalDay", [x]), do: "to_days(CAST(#{ttl_sql(x)} AS INTEGER))"
  defp call("toIntervalHour", [x]), do: "to_hours(CAST(#{ttl_sql(x)} AS BIGINT))"
  defp call("least", args), do: "least(" <> Enum.map_join(args, ", ", &ttl_sql/1) <> ")"
  defp call("if", [c, a, b]), do: "if(#{ttl_sql(c)}, #{ttl_sql(a)}, #{ttl_sql(b)})"
  defp call(f, args), do: f <> "(" <> Enum.map_join(args, ", ", &ttl_sql/1) <> ")"

  # splits at top-level commas (outside parentheses and quotes); parts trimmed
  @doc false
  def split_top(text) do
    {parts, cur, _, _} =
      text
      |> String.graphemes()
      |> Enum.reduce({[], [], 0, false}, fn
        "'", {ps, cur, d, q} -> {ps, ["'" | cur], d, not q}
        "(", {ps, cur, d, false} -> {ps, ["(" | cur], d + 1, false}
        ")", {ps, cur, d, false} -> {ps, [")" | cur], d - 1, false}
        ",", {ps, cur, 0, false} -> {[cur | ps], [], 0, false}
        ch, {ps, cur, d, q} -> {ps, [ch | cur], d, q}
      end)

    [cur | parts]
    |> Enum.reverse()
    |> Enum.map(&(&1 |> Enum.reverse() |> Enum.join() |> String.trim()))
    |> Enum.reject(&(&1 == ""))
  end
end
