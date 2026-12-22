defmodule Ket.Traces.Edge do
  @moduledoc """
  Which kept requests an edge's request ids belong to (27 §10.2, 28 §11.1): the matcher shared by Railway's HTTP logs
  (`Ket.Railway.Edge`) and Cloudflare's (`Ket.Cloudflare.Logpush`). A match has what an `edge_http_logs` row copies
  from its trace: `env`, `request_id`, `user_id`, `retention_days`.
  """
  alias Ket.Error

  @columns "toString(env_id), edge_request_id, deployment_id, toString(request_id), toString(user_id), " <>
             "retention_days, trace_id, toUnixTimestamp64Milli(ts)"

  @doc "The columns `trace/1` reads, for another query on `request_traces`."
  @spec columns() :: String.t()
  def columns, do: @columns

  @doc false
  def match_sql do
    """
    SELECT #{@columns}
    FROM request_traces
    WHERE ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')
      AND edge_request_id IN {ids:Array(String)}
    """
  end

  @doc "The kept traces with one of `ids` as edge request id that started in `from..to` (unix ms), by that id. `opts`: `:conn`."
  @spec match([String.t()], integer(), integer(), keyword()) ::
          {:ok, %{String.t() => map()}} | {:error, Error.t()}
  def match(ids, from, to, opts \\ [])
  def match([], _from, _to, _opts), do: {:ok, %{}}

  def match(ids, from, to, opts) do
    params = %{"from" => from, "to" => to, "ids" => ids}

    case Ket.Analytics.query({match_sql(), params}, conn: Keyword.get(opts, :conn, :read)) do
      {:ok, %{rows: rows}} ->
        {:ok, rows |> Enum.map(&trace/1) |> Map.new(&{&1.edge_request_id, &1})}

      {:error, _} ->
        unavailable()
    end
  catch
    :exit, _ -> unavailable()
  end

  defp unavailable, do: {:error, Error.new(:unavailable, "analytics store unavailable")}

  @doc "One row of `columns/0`."
  @spec trace(list()) :: map()
  def trace([env, eid, dep, rid, user, retention, tid, ts]) do
    %{
      env: Ket.ID.encode("env", Ecto.UUID.dump!(to_string(env))),
      edge_request_id: eid,
      deployment_id: dep,
      request_id: Ecto.UUID.dump!(to_string(rid)),
      user_id: Ecto.UUID.dump!(to_string(user)),
      retention_days: int(retention),
      trace_id: tid,
      ts: int(ts)
    }
  end

  defp int(n) when is_integer(n), do: n
  defp int(s) when is_binary(s), do: String.to_integer(s)
end
