defmodule Ket.Analytics.DuckDB.Conn do
  @moduledoc """
  Statements on one duckdbex connection, with DuckDB errors mapped to `%Ket.Analytics.Error{}` (11 §3.2).

  Error kinds come from the DuckDB exception type: a conversion, constraint or out-of-range error while writing is
  `:rejected` (the data never fits, so the batcher bisects to the row), an RE2 compile error is `:bad_regex`,
  `Out of Memory` is `:memory`, `INTERRUPT` is `:cancelled`; the rest is `:failed`. `code` is nil (DuckDB has no
  numeric codes); the message can echo query text and data, so callers never log it.
  """

  alias Ket.Analytics.DuckDB.Values
  alias Ket.Analytics.{Error, Result}

  @rejected ["Conversion", "Constraint", "Out of Range", "Invalid Input"]
  # RE2's compile errors, as DuckDB reports them (`Invalid Input Error: missing ): (`)
  @re2 ~r/missing \)|missing \]|bad repetition|invalid escape|invalid character class|trailing \\|invalid named capture|invalid perl operator|bad character class|unexpected \)|invalid repetition size/

  @doc "Runs `sql`; `{:ok, %Result{}}` with decoded rows, or `{:error, %Error{}}`."
  @spec query(reference, String.t(), list | map, :read | :write) ::
          {:ok, Result.t()} | {:error, Error.t()}
  def query(conn, sql, params \\ [], context \\ :read) do
    res =
      if params in [[], %{}],
        do: Duckdbex.query(conn, sql),
        else: Duckdbex.query(conn, sql, params)

    case res do
      {:ok, ref} ->
        cols = Duckdbex.columns(ref)

        rows =
          ref |> Duckdbex.fetch_all() |> Enum.map(&Enum.map(&1, fn v -> Values.decode(v) end))

        Duckdbex.release(ref)
        {:ok, %Result{columns: cols, rows: rows, num_rows: length(rows), meta: %{}}}

      {:error, msg} ->
        {:error, error(msg, context)}
    end
  end

  @doc "Like `query/4` in a write, raising the error."
  @spec exec!(reference, String.t(), list | map) :: Result.t()
  def exec!(conn, sql, params \\ []) do
    case query(conn, sql, params, :write) do
      {:ok, r} -> r
      {:error, e} -> raise e
    end
  end

  @doc "The neutral error of a DuckDB error message (`context`: a write maps bad data to `:rejected`)."
  @spec error(term, :read | :write) :: Error.t()
  def error(msg, context) do
    {type, text} = parse(msg)

    kind =
      cond do
        type == "Out of Memory" -> :memory
        type in ["INTERRUPT", "Interrupt"] -> :cancelled
        type == "Invalid Input" and text =~ @re2 -> :bad_regex
        context == :write and type in @rejected -> :rejected
        true -> :failed
      end

    %Error{kind: kind, code: nil, message: text}
  end

  # duckdbex reports `"<Type> Error: <text>"`, or a JSON object for some errors
  defp parse(msg) when is_binary(msg) do
    case Jason.decode(msg) do
      {:ok, %{"exception_type" => t} = m} -> {t, m["exception_message"] || msg}
      _ -> parse_text(msg)
    end
  end

  defp parse(other), do: {nil, inspect(other)}

  defp parse_text(msg) do
    case Regex.run(~r/\A([A-Za-z ]+?) Error: (.*)\z/s, msg) do
      [_, t, text] -> {t, text}
      nil -> {nil, msg}
    end
  end
end
