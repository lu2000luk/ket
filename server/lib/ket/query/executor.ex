defmodule Ket.Query.Executor do
  @moduledoc """
  Runs compiled statements through `Ket.Analytics` (the `:read` pool by default, `readonly = 2`) and maps
  analytics errors (`%Ket.Analytics.Error{}`, by `kind`) to `%Ket.Error{}`. The SQL and the database message are
  kept out of the error (the message can echo query text), except for a user-caused regex or timezone error.
  """
  alias Ket.Analytics.Error, as: AError
  alias Ket.Error
  alias Ket.Query.{Compiled, Result}

  @doc """
  Options: `:conn`, `:query_id`; for the SQL editor also `:username`, `:password`, `:database` (run as that
  ClickHouse user; DuckDB: the env schema), `:raw` (a query in the backend's own dialect, not KetQL: no `Ket.Analytics.Dialect.rewrite/2`), `:trusted`
  (Ket's own editor statement), `:format` (`rows` is then the raw body) and `ch_message: true` (the ClickHouse message goes into
  `details.message`; it can echo the query text, so only for callers who wrote the query).
  """
  @spec run(Compiled.t(), keyword) :: {:ok, Result.t()} | {:error, Error.t()}
  def run(%Compiled{} = c, opts \\ []) do
    conn = Keyword.get(opts, :conn, :read)
    settings = if id = opts[:query_id], do: [query_id: id] ++ c.settings, else: c.settings
    t0 = System.monotonic_time(:millisecond)

    # past ClickHouse's own limit, so a slow query ends as `query_timeout`, not a client-side disconnect
    timeout = (Keyword.get(c.settings, :max_execution_time, 30) + 5) * 1000

    q_opts =
      [conn: conn, settings: settings, timeout: timeout] ++
        Keyword.take(opts, [:username, :password, :database, :format, :raw, :trusted])

    case Ket.Analytics.query({c.sql, c.params}, q_opts) do
      {:ok, r} ->
        meta =
          %{query_ms: System.monotonic_time(:millisecond) - t0}
          |> Map.merge(Map.take(r.meta, [:rows_read, :bytes_read]))

        {:ok, %Result{columns: r.columns, rows: r.rows, meta: meta}}

      {:error, %AError{} = e} ->
        {:error, if(opts[:ch_message], do: with_message(map_error(e), e), else: map_error(e))}

      # refused by the backend before it ran (the DuckDB editor's parse-tree check)
      {:error, %Error{} = e} ->
        {:error, e}

      {:error, e} ->
        {:error, Error.ch_unavailable(__MODULE__, e)}
    end
  end

  @doc "The `%Ket.Error{}` of an analytics error."
  @spec map_error(AError.t()) :: Error.t()
  def map_error(%AError{kind: :timeout}),
    do: with_status(Error.new(:query_timeout, "query exceeded its time limit"), 504)

  def map_error(%AError{kind: :row_limit}),
    do: with_status(Error.new(:query_limit, "query exceeded a row limit"), 422)

  def map_error(%AError{kind: :memory}),
    do: with_status(Error.new(:query_limit, "query exceeded its memory limit"), 422)

  def map_error(%AError{kind: :cancelled}),
    do: with_status(Error.new(:query_cancelled, "query was cancelled"), 499)

  def map_error(%AError{kind: :bad_regex}),
    do: Error.new(:invalid_input, "invalid regular expression")

  # a construct the backend's dialect has no equivalent for (Doris, `Ket.Analytics.Doris.Compat.unsupported/1`)
  def map_error(%AError{code: "capability_missing", message: m}),
    do: Error.new(:capability_missing, m)

  # text the Doris rewrite cannot parse (unbalanced brackets, …)
  def map_error(%AError{code: "invalid_input", message: m}), do: Error.new(:invalid_input, m)

  def map_error(%AError{code: code}),
    do: with_status(Error.new(:query_failed, "query failed", %{ch_code: code}), 502)

  defp with_status(e, status), do: %{e | status: status}

  defp with_message(e, ch),
    do: %{e | details: Map.put(e.details, :message, String.slice(Exception.message(ch), 0, 2000))}
end
