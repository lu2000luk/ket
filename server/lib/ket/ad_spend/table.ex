defmodule Ket.AdSpend.Table do
  @moduledoc """
  Analytics-table spend sources (22 §9.6, `kind = "table"`): spend that already sits in the warehouse (a table or
  view the SQL editor reads: its `ket_sql` views, an imported or ELT table, or a saved SQL view of the project).

  `table_ref` is `%{"table" => name}` (`name` or `database.name`, plain identifiers). Each `fields` entry of the
  column map is a column (a plain identifier), a constant (applied after the query) or an expression (`{expr}`,
  ClickHouse SQL as the SQL editor's KetQL takes it; DuckDB reads it through the function shim and Doris through
  `Ket.Analytics.Dialect.rewrite/2`). One statement per run:

      SELECT toDate(<date>) AS date, <spend> AS spend, … FROM <table>
      WHERE toDate(<date>) >= {from:Date} AND toDate(<date>) <= {to:Date}

  over the restatement window (the first run reads from 1970-01-01). It runs through `Ket.Insights.SQL.download/3`
  as the environment's own SQL user, so the env scope is the SQL editor's (02 §10.7, OD-42): on ClickHouse the
  env user's row-policy views, on DuckDB the parse-tree check; an expression cannot reach another environment.
  Expressions are refused when they hold `;`, comments or unbalanced parentheses or quotes, before the editor's own
  statement checks.

  As built (#542): the rows come back to Ket and pass `Ket.AdSpend.Rows` (validation, FX, merge by key) before
  `Ket.AdSpend.Store.write/4`, instead of an `INSERT … SELECT` on the server, so FX conversion and the replace by
  `version` stay one code path on all three backends. shortcut: at most 99 999 rows per run (the editor's
  download cap); a larger window is an error naming the cap, aggregate by day and campaign in a view; upgrade to a
  server-side insert-select when a source needs more.
  """
  alias Ket.AdSpend.Source
  alias Ket.Insights.{Saved, SQL}

  @ident ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/
  @table ~r/\A[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z_][A-Za-z0-9_]*)?\z/
  @epoch ~D[1970-01-01]

  @doc "Validates a `table_ref` (`%{\"table\" => name}`): `:ok` or `{:error, message}`."
  @spec validate_ref(term()) :: :ok | {:error, String.t()}
  def validate_ref(%{"table" => t} = ref) when is_binary(t) do
    cond do
      Map.keys(ref) -- ["table"] != [] ->
        {:error, "table takes only table"}

      t =~ @table and byte_size(t) <= 128 ->
        :ok

      true ->
        {:error, "table must be a table or view name (letters, digits, _; database.name allowed)"}
    end
  end

  def validate_ref(_), do: {:error, "table must be {table: name}"}

  @doc """
  Validates a table source's column map fields: columns are plain identifiers, expressions hold no `;`, comments
  or unbalanced parentheses and quotes. `:ok` or `{:error, message}`.
  """
  @spec validate_fields(map()) :: :ok | {:error, String.t()}
  def validate_fields(fields) do
    Enum.reduce_while(fields, :ok, fn
      {f, %{"column" => c}}, :ok ->
        if c =~ @ident,
          do: {:cont, :ok},
          else:
            {:halt,
             {:error,
              "column_map field #{f}: table columns are plain identifiers; use {expr} for #{inspect(c)}"}}

      {f, %{"expr" => e}}, :ok ->
        case expr_ok(e) do
          :ok -> {:cont, :ok}
          {:error, why} -> {:halt, {:error, "column_map field #{f}: #{why}"}}
        end

      _, :ok ->
        {:cont, :ok}
    end)
  end

  @doc false
  # the SQL-shaped checks of one expression (the SQL editor checks the whole statement again)
  def expr_ok(e) do
    cond do
      String.contains?(e, [";", "--", "/*", "*/", "#"]) ->
        {:error, "an expression holds no ; or comments"}

      not balanced?(e) ->
        {:error, "unbalanced parentheses or quotes in the expression"}

      true ->
        :ok
    end
  end

  defp balanced?(e), do: balanced?(e, 0, nil)
  defp balanced?(<<>>, depth, quote), do: depth == 0 and quote == nil
  defp balanced?(<<"\\", _::utf8, rest::binary>>, d, q) when q != nil, do: balanced?(rest, d, q)
  defp balanced?(<<q::utf8, rest::binary>>, d, q), do: balanced?(rest, d, nil)
  defp balanced?(<<_::utf8, rest::binary>>, d, q) when q != nil, do: balanced?(rest, d, q)

  defp balanced?(<<c::utf8, rest::binary>>, d, nil) when c in [?', ?", ?`],
    do: balanced?(rest, d, c)

  defp balanced?(<<"(", rest::binary>>, d, nil), do: balanced?(rest, d + 1, nil)
  defp balanced?(<<")", _::binary>>, 0, nil), do: false
  defp balanced?(<<")", rest::binary>>, d, nil), do: balanced?(rest, d - 1, nil)
  defp balanced?(<<_::utf8, rest::binary>>, d, nil), do: balanced?(rest, d, nil)

  @doc """
  The statement of a table source: `{sql, consts}` where `consts` are the constant fields applied to each row.
  """
  @spec statement(map(), map()) :: {:ok, String.t(), map()} | {:error, String.t()}
  def statement(table_ref, map) do
    fields = map["fields"] || %{}

    with :ok <- validate_ref(table_ref),
         :ok <- validate_fields(fields),
         :ok <- required(fields) do
      sql_fields = for {f, spec} <- fields, not Map.has_key?(spec, "const"), do: {f, sql(spec)}
      consts = for {f, %{"const" => c}} <- fields, into: %{}, do: {f, to_string(c)}
      date = sql(fields["date"])

      select =
        Enum.map_join(Enum.sort(sql_fields), ", ", fn
          {"date", e} -> "toDate(#{e}) AS date"
          {f, e} -> "#{e} AS #{f}"
        end)

      {:ok,
       "SELECT #{select} FROM #{table_ref["table"]} WHERE toDate(#{date}) >= {from:Date} " <>
         "AND toDate(#{date}) <= {to:Date}", consts}
    end
  end

  defp required(fields) do
    cond do
      not match?(%{"column" => _}, fields["date"]) and not match?(%{"expr" => _}, fields["date"]) ->
        {:error, "the column map needs date (a column or an expression)"}

      not Map.has_key?(fields, "spend") ->
        {:error, "the column map needs spend"}

      not Map.has_key?(fields, "campaign_id") and not Map.has_key?(fields, "campaign_name") ->
        {:error, "the column map needs campaign_id or campaign_name"}

      true ->
        :ok
    end
  end

  defp sql(%{"column" => c}), do: c
  defp sql(%{"expr" => e}), do: "(" <> e <> ")"

  @doc """
  Reads source `s`'s rows from `from` to `to` (nil: from 1970-01-01) as `{:ok, rows, []}` (string-keyed maps for
  `Ket.AdSpend.Rows.normalize/3`, `"_line"` the result row) or `{:error, message}`.
  """
  @spec fetch(Source.t(), Date.t() | nil, Date.t()) :: {:ok, [map()], []} | {:error, String.t()}
  def fetch(%Source{} = s, from, to) do
    with {:ok, sql, consts} <- statement(s.table_ref || %{}, s.column_map || %{}) do
      input = %{query: sql, params: %{"from" => iso(from || @epoch), "to" => iso(to)}}

      case SQL.download(input, opts(s), "rows") do
        {:ok, %{meta: %{truncated: true}}} ->
          {:error,
           "the window holds more than 99 999 rows: aggregate by day and campaign in a view"}

        {:ok, %{columns: cols, rows: rows}} ->
          {:ok, to_rows(Enum.map(cols, & &1.name), rows, consts), []}

        {:error, %{message: m}} ->
          {:error, m}
      end
    end
  end

  defp to_rows(names, rows, consts) do
    rows
    |> Enum.with_index(1)
    |> Enum.map(fn {r, i} ->
      names
      |> Enum.zip(r)
      |> Map.new()
      |> Map.merge(consts)
      |> Map.update("date", nil, &to_date/1)
      |> Map.put("_line", i)
    end)
  end

  # what Ket.Insights.SQL needs outside an Op call (Ket.Ops.SQL.Common.opts/2): the env, the base database, the
  # secret, the project's saved views; `config :ket, Ket.AdSpend, sql: [...]` points tests at their pools
  defp opts(s) do
    boot = Application.get_env(:ket, :boot, [])

    [
      env_id: s.env_id,
      database: database(boot[:ch_url]),
      secret: boot[:secret_key_base],
      cluster: boot[:ch_cluster],
      request_id: "ad_spend:" <> s.id,
      op: "ad_spend_sources.sync",
      views: Saved.views(s.project_id)
    ]
    |> Keyword.merge(Application.get_env(:ket, Ket.AdSpend, [])[:sql] || [])
  end

  defp database(url) do
    case url && URI.parse(url).path do
      p when p in [nil, "", "/"] -> "ket"
      p -> String.trim_leading(p, "/")
    end
  end

  # backends answer a Date as "YYYY-MM-DD" (or with a time): a Date for `Ket.AdSpend.Rows`
  defp to_date(v) when is_binary(v) do
    case v |> String.slice(0, 10) |> Date.from_iso8601() do
      {:ok, d} -> d
      _ -> v
    end
  end

  defp to_date(v), do: v

  defp iso(d), do: Date.to_iso8601(d)
end
