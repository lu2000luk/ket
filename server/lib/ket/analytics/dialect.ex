defmodule Ket.Analytics.Dialect do
  @moduledoc """
  SQL fragments per construct (11 §3.4): the compilers write portable SQL and ask the active dialect
  (`Ket.Analytics.dialect/0`) for every construct that differs between backends. Each callback returns SQL text
  (iodata-safe strings); arguments that are SQL are already rendered expressions, never user input (user values
  are bound parameters).

  Placeholders: a statement names its parameters `{name:Type}` with the logical types of `Ket.Query.Params`
  (`String`, `UUID`, `Int64`, `UInt64`, `Float64`, `Array(...)`), written by `param/2`; `render/2` turns them into
  the backend's own placeholders right before the statement runs (ClickHouse: unchanged).

  `Ket.Analytics.Dialect.CH` returns exactly the text the compilers wrote before #191, so the ClickHouse golden SQL
  (`test/support/golden/clickhouse`) is byte-identical across the refactor.
  """

  @type sql :: String.t()
  @type unit :: String.t()
  @type mode :: :approx | :exact

  # parameters and identifiers
  @callback param(name :: String.t(), type :: String.t()) :: sql
  @callback render(sql :: iodata, params :: map) :: {iodata, map | list}
  @callback quote_ident(name :: String.t()) :: sql
  @callback lit(text :: String.t()) :: sql

  # tables
  @callback final(table :: sql) :: sql
  @callback sample(table :: sql, fraction :: float) :: sql
  @callback canon(expr :: sql, canon_fn :: String.t()) :: sql

  # time
  @callback time_bucket(unit, expr :: sql) :: sql
  @callback period_index(unit, expr :: sql) :: sql
  @callback floor_hour(expr :: sql) :: sql
  @callback start_of_day(expr :: sql) :: sql
  @callback to_tz(expr :: sql, tz :: sql) :: sql
  @callback date_diff(unit, a :: sql, b :: sql) :: sql
  @callback from_unix_ms(expr :: sql) :: sql

  # aggregates
  @callback arg_max(value :: sql, key :: sql, cond :: sql | nil) :: sql
  @callback arg_min(value :: sql, key :: sql, cond :: sql | nil) :: sql
  @callback uniq(expr :: sql, mode, cond :: sql | nil) :: sql
  @callback merge(kind :: :uniq | :arg_min | :arg_max | :arg_max_if | :sum | :count, col :: sql) ::
              sql
  @callback quantiles(expr :: sql, qs :: [float], cond :: sql | nil, mode) :: sql
  @callback count_if(cond :: sql) :: sql
  @callback sum_if(expr :: sql, cond :: sql) :: sql
  @callback group_list(expr :: sql) :: sql

  # lists
  @callback array_join(list :: sql, alias :: String.t()) :: sql
  @callback unnest(list :: sql) :: sql
  @callback list_map(lambda :: sql, list :: sql) :: sql
  @callback list_filter(lambda :: sql, list :: sql) :: sql
  @callback list_sort(list :: sql) :: sql
  @callback list_slice(list :: sql, offset :: sql, len :: sql) :: sql
  @callback list_has(list :: sql, value :: sql) :: sql
  @callback fold(lambda :: sql, list :: sql, init :: sql) :: sql
  @doc "`n` empty funnel attempt states `(live, reached)`, each a pair of empty `UInt64` lists: a fold's start."
  @callback funnel_states(n :: pos_integer) :: sql
  @doc """
  `{first, ref}`: `first` evaluates `expr` where it stands (ClickHouse: `expr AS name`), `ref` reads it again later
  in the same expression (ClickHouse: `name`; DuckDB has no aliases inside an expression: `expr` again).
  """
  @callback inline_alias(expr :: sql, name :: String.t()) :: {sql, sql}

  # funnels, retention, windows
  @callback window_funnel(window_s :: pos_integer, ts :: sql, conds :: [sql]) :: sql
  @callback retention(conds :: [sql]) :: sql
  @callback lag(expr :: sql, n :: pos_integer, default :: sql) :: sql
  @callback limit_by(n :: pos_integer, keys :: sql) :: sql
  @doc """
  `body` (a SELECT) ordered by `keys` and `col` with every bucket of `col` from `from_fill` to `to_fill` (the
  scalars of `Ket.Query.Range.with_sql/4`, step 1 `unit`: `MINUTE` … `YEAR`, local calendar units in the `tz`
  param) present for each distinct `keys` value; an added row has `defaults` (`[{column, sql}]`) for the other
  columns. ClickHouse: `ORDER BY … WITH FILL` on a new line indented `indent`.
  """
  @callback fill(
              body :: sql,
              keys :: [sql],
              col :: sql,
              unit :: String.t(),
              defaults :: [{String.t(), sql}],
              indent :: String.t()
            ) :: sql

  # strings, JSON, hashes
  @callback regex_match(expr :: sql, re :: sql) :: sql
  @callback regex_extract(expr :: sql, re :: sql) :: sql
  @callback regex_replace_all(expr :: sql, re :: sql, by :: sql) :: sql
  @callback hash64(expr :: sql) :: sql
  @callback uuid_v7_time(expr :: sql) :: sql
  @doc "The UTC offset (seconds) of zone `tz` at unix second `x`."
  @callback tz_offset(x :: sql, tz :: sql) :: sql
  @doc """
  `x` `op` (`"+"` / `"-"`) `n` `unit`s of calendar time in the `tz` param's zone (`x` is a value in that zone:
  ClickHouse `toTimeZone(…, {tz:String})`, a bucket start, `from_fill`).
  """
  @callback shift_local(x :: sql, op :: String.t(), n :: sql | integer, unit :: String.t()) :: sql
  @doc "`(values, counts)`: the sorted distinct values of `x` in the group and how often each occurs."
  @callback histogram(x :: sql) :: sql
  @doc "Date `x` plus `n` days, still a date (`add_days/2` is the stores' timestamp form)."
  @callback date_add_days(x :: sql, n :: sql) :: sql
  @doc "The local date of `x`, a value in the `tz` param's zone (ClickHouse: the value's own zone)."
  @callback local_date(x :: sql) :: sql
  @callback json_string(json_text :: sql) :: sql
  @callback json_text(col :: sql, path :: [String.t()]) :: sql
  @doc """
  The top-level JSON value at `key` of `col` as text whatever its type (`'POST'`, `'200'`, `'12.5'`, `'true'`), `''`
  when absent: `json_text/2` gives `''` for a number on ClickHouse.
  """
  @callback json_scalar(col :: sql, key :: String.t()) :: sql
  @callback json_keys(col :: sql) :: sql

  # conditionals
  @callback if_(cond :: sql, a :: sql, b :: sql) :: sql
  @callback multi_if([sql]) :: sql
  @callback if_null(a :: sql, b :: sql) :: sql

  # statement level
  @callback explain_estimate(sql) :: sql

  # backends without native TTLs (`Ket.Analytics.Janitor`): the predicate of rows a ClickHouse TTL expression has
  # expired by the `{now:DateTime64(3)}` parameter
  @callback ttl_expired(ch_ttl :: sql) :: sql

  # the stores' constructs (#195: DSR, retention, squash, exports). Optional, so a backend's dialect gains them with
  # its stores issue (#198 for Doris); every store of a backend calls them.
  @callback str(expr :: sql) :: sql
  # lowercase hex MD5 of a string: the same text on every backend (a cross-backend deterministic order, #417)
  @callback md5_hex(expr :: sql) :: sql
  # lowercase hex SHA-256 of a string: matches the hashed ids of a peer's erasure log (21 §9.2, #412)
  @callback sha256_hex(expr :: sql) :: sql
  @callback now64() :: sql
  @callback from_unix_s(expr :: sql) :: sql
  @callback to_datetime(expr :: sql) :: sql
  @callback to_unix_ms(expr :: sql) :: sql
  @callback time_ms(expr :: sql) :: sql
  @callback add_days(expr :: sql, days :: sql) :: sql
  @callback lower(expr :: sql) :: sql
  @callback to_float(expr :: sql) :: sql
  @callback position(haystack :: sql, needle :: sql) :: sql
  @callback in_list(expr :: sql, list :: sql) :: sql
  @callback lookup(expr :: sql, from_list :: sql, to_list :: sql) :: sql
  @callback list_concat(a :: sql, b :: sql) :: sql
  @callback json_array_field(col :: sql, key :: String.t(), field :: String.t()) :: sql
  @doc """
  JSON column (or JSON text column when `text?`) `col` without the top-level `keys` (literals): a limit on sensitive
  information (14 §14.1). A key that was there may stay with a null value.
  """
  @callback json_drop(col :: sql, keys :: [String.t()], text? :: boolean) :: sql
  @callback json_row(columns :: [String.t()]) :: sql
  @callback star_except(columns :: [String.t()]) :: sql
  # a keyset seek: the row `lhs` sorts after `rhs` (lists of expressions, same length)
  @callback tuple_gt(lhs :: [sql], rhs :: [sql]) :: sql

  @optional_callbacks ttl_expired: 1,
                      str: 1,
                      md5_hex: 1,
                      sha256_hex: 1,
                      now64: 0,
                      from_unix_s: 1,
                      to_datetime: 1,
                      to_unix_ms: 1,
                      time_ms: 1,
                      add_days: 2,
                      lower: 1,
                      to_float: 1,
                      position: 2,
                      in_list: 2,
                      lookup: 3,
                      list_concat: 2,
                      json_array_field: 3,
                      json_row: 1,
                      star_except: 1,
                      tuple_gt: 2
  @doc """
  The statement as the backend runs it, for a dialect whose compilers' output still holds ClickHouse forms
  (Doris, #197: `Ket.Analytics.Doris.Compat`); the goldens record it. Without it the text runs unchanged.
  """
  @callback rewrite(sql) :: sql
  @optional_callbacks rewrite: 1

  @doc "`sql` as `dialect` runs it (`rewrite/1` when the dialect has one)."
  @spec rewrite(module, iodata) :: iodata
  def rewrite(dialect, sql) do
    # ensure_loaded: dev/test load modules lazily, so an unloaded dialect would look rewrite-less
    if Code.ensure_loaded?(dialect) and function_exported?(dialect, :rewrite, 1),
      do: dialect.rewrite(sql),
      else: sql
  end
end
