defmodule Ket.Query.Executor do
  @moduledoc """
  Runs compiled statements on a `Ch` pool (`Ket.CH.Read` by default, `readonly = 2`) and maps ClickHouse errors
  to `%Ket.Error{}`. The SQL and the ClickHouse message are kept out of the error (the message can echo query
  text), except for a user-caused regex or timezone error.
  """
  alias Ket.Error
  alias Ket.Query.{Compiled, Result}

  # TIMEOUT_EXCEEDED, TOO_MANY_ROWS, TOO_MANY_BYTES, TOO_MANY_ROWS_OR_BYTES, MEMORY_LIMIT_EXCEEDED, QUERY_WAS_CANCELLED
  @timeout 159
  @row_limits [158, 307, 396]
  @memory 241
  @cancelled 394
  @bad_regex 427

  @doc """
  Options: `:conn`, `:query_id`; for the SQL editor also `:username`, `:password`, `:database` (run as that
  ClickHouse user), `:format` (`rows` is then the raw body) and `ch_message: true` (the ClickHouse message goes into
  `details.message`; it can echo the query text, so only for callers who wrote the query).
  """
  @spec run(Compiled.t(), keyword) :: {:ok, Result.t()} | {:error, Error.t()}
  def run(%Compiled{} = c, opts \\ []) do
    conn = Keyword.get(opts, :conn, Ket.CH.Read)
    settings = if id = opts[:query_id], do: [query_id: id] ++ c.settings, else: c.settings
    t0 = System.monotonic_time(:millisecond)

    # past ClickHouse's own limit, so a slow query ends as `query_timeout`, not a client-side disconnect
    timeout = (Keyword.get(c.settings, :max_execution_time, 30) + 5) * 1000

    ch_opts =
      [settings: settings, timeout: timeout] ++
        Keyword.take(opts, [:username, :password, :database, :format])

    case Ch.query(conn, c.sql, c.params, ch_opts) do
      {:ok, %Ch.Result{} = r} ->
        meta =
          %{query_ms: System.monotonic_time(:millisecond) - t0} |> Map.merge(summary(r.headers))

        {:ok, %Result{columns: r.columns, rows: r.rows, meta: meta}}

      {:error, %Ch.Error{code: code} = e} ->
        {:error,
         if(opts[:ch_message], do: with_message(map_error(code), e), else: map_error(code))}

      {:error, _} ->
        {:error, Error.new(:unavailable, "analytics store unavailable")}
    end
  end

  @doc false
  def map_error(@timeout),
    do: with_status(Error.new(:query_timeout, "query exceeded its time limit"), 504)

  def map_error(c) when c in @row_limits,
    do: with_status(Error.new(:query_limit, "query exceeded a row limit"), 422)

  def map_error(@memory),
    do: with_status(Error.new(:query_limit, "query exceeded its memory limit"), 422)

  def map_error(@cancelled),
    do: with_status(Error.new(:query_cancelled, "query was cancelled"), 499)

  def map_error(@bad_regex), do: Error.new(:invalid_input, "invalid regular expression")

  def map_error(code),
    do: with_status(Error.new(:query_failed, "query failed", %{ch_code: code}), 502)

  defp with_status(e, status), do: %{e | status: status}

  defp with_message(e, ch),
    do: %{e | details: Map.put(e.details, :message, String.slice(Exception.message(ch), 0, 2000))}

  defp summary(headers) do
    with {_, json} <- List.keyfind(headers || [], "x-clickhouse-summary", 0),
         {:ok, %{} = m} <- Jason.decode(json) do
      %{rows_read: to_int(m["read_rows"]), bytes_read: to_int(m["read_bytes"])}
    else
      _ -> %{}
    end
  end

  defp to_int(v) when is_binary(v), do: String.to_integer(v)
  defp to_int(v) when is_integer(v), do: v
  defp to_int(_), do: nil
end
