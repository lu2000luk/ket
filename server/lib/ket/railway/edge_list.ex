defmodule Ket.Railway.EdgeList do
  @moduledoc """
  The stored edge HTTP logs of an env, Railway's and Cloudflare's (27 §11.2, 28 §14, #568, #584): `railway_edge.list` and `railway_edge.list_instance`, the
  `/requests` list when it filters by the edge's status or shows the requests Ket never saw (edge only). Newest
  first in a time range (default the last 24 hours), paged by `(ts, edge_request_id)`. The SQL is the neutral form
  `Ket.Analytics` renders per dialect; every value is a bound parameter.
  """
  alias Ket.Error
  alias Ket.Railway.Edge

  @max_limit 200
  @day_ms 86_400_000
  # (ts, edge_request_id) below the cursor, spelled out: Doris has no row-value comparison
  @cursor_cond "(ts < fromUnixTimestamp64Milli({c_ts:Int64}, 'UTC') OR " <>
                 "(ts = fromUnixTimestamp64Milli({c_ts:Int64}, 'UTC') AND edge_request_id < {c_id:String}))"
  @filters [
    {:status, "status = {status:UInt16}"},
    {:edge_kind, "edge_kind = {edge_kind:String}"},
    {:edge_region, "edge_region = {edge_region:String}"},
    {:replica_id, "replica_id = {replica_id:String}"},
    {:deployment_id, "deployment_id = {deployment_id:String}"},
    {:service_id, "service_id = {service_id:String}"}
  ]

  @doc """
  Edge HTTP logs of `env_id` (`env_...`), newest first. `filters`: `from` / `to` (DateTime, default the last 24 h),
  `edge_only` (true: only requests Ket never saw; false: only matched ones), `status`, `status_class` (2..5),
  `edge_kind`, `edge_region`, `replica_id`, `deployment_id`, `service_id`, `limit` (1..200, default 50), `after`.
  `opts`: `:conn`, `:mask_pii`. `{:ok, %{logs: [...], next}}`.
  """
  @spec list(String.t(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def list(env_id, filters, opts \\ []) do
    limit = min(filters[:limit] || 50, @max_limit)

    with {:ok, env} <- env_uuid(env_id),
         {:ok, cursor} <- cursor(filters[:after]),
         {:ok, rows} <-
           query(opts, list_sql(conds(filters, cursor)), params(env, filters, cursor, limit)) do
      page = rows |> Enum.take(limit) |> Enum.map(&Edge.view(&1, opts))
      next = if length(rows) > limit, do: encode_cursor(List.last(page))
      {:ok, %{logs: page, next: next}}
    end
  end

  @doc false
  # the list statement for `conds` (beyond env and range), public for the dialect goldens
  def list_sql(conds) do
    where =
      Enum.join(
        [
          "env_id = {env:UUID}",
          "ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC')",
          "ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')" | conds
        ],
        " AND "
      )

    """
    SELECT #{Edge.select_columns()} FROM #{Ket.Analytics.dialect().final("edge_http_logs")}
    WHERE #{where}
    ORDER BY ts DESC, edge_request_id DESC LIMIT {limit:UInt32}
    """
  end

  @doc false
  # every optional condition, for the dialect goldens
  def all_conds,
    do:
      conds(
        %{
          status: 1,
          edge_kind: "x",
          edge_region: "x",
          replica_id: "x",
          deployment_id: "x",
          service_id: "x",
          status_class: 5,
          edge_only: true
        },
        {0, ""}
      ) ++
        conds(%{edge_only: false}, nil)

  defp conds(f, cursor) do
    for({k, clause} <- @filters, f[k] not in [nil, ""], do: clause) ++
      Enum.reject(
        [
          f[:status_class] && "status >= {s_lo:UInt16} AND status < {s_hi:UInt16}",
          f[:edge_only] == true && "edge_only = 1",
          f[:edge_only] == false && "edge_only = 0",
          cursor && @cursor_cond
        ],
        &(&1 in [nil, false])
      )
  end

  defp params(env, f, cursor, limit) do
    now = System.system_time(:millisecond)
    to = ms(f[:to]) || now
    from = ms(f[:from]) || to - @day_ms

    base =
      for {k, _} <- @filters, f[k] not in [nil, ""], into: %{}, do: {Atom.to_string(k), f[k]}

    base
    |> Map.merge(%{"env" => env, "from" => from, "to" => to, "limit" => limit + 1})
    |> Map.merge(class(f[:status_class]))
    |> Map.merge(
      if(cursor, do: %{"c_ts" => elem(cursor, 0), "c_id" => elem(cursor, 1)}, else: %{})
    )
  end

  defp class(nil), do: %{}
  defp class(c), do: %{"s_lo" => c * 100, "s_hi" => c * 100 + 100}

  defp ms(%DateTime{} = d), do: DateTime.to_unix(d, :millisecond)
  defp ms(_), do: nil

  defp env_uuid(env_id) do
    case Ket.ID.decode(to_string(env_id), "env") do
      {:ok, bin} -> {:ok, Ecto.UUID.cast!(bin)}
      :error -> {:error, Error.new(:invalid_input, "env_id is not an env_ id")}
    end
  end

  defp cursor(nil), do: {:ok, nil}

  defp cursor(c) do
    with {:ok, raw} <- Base.url_decode64(c, padding: false),
         [ts, id] <- String.split(raw, ":", parts: 2),
         {ts, ""} <- Integer.parse(ts) do
      {:ok, {ts, id}}
    else
      _ -> {:error, Error.new(:invalid_input, "after is not a cursor of this list")}
    end
  end

  defp encode_cursor(l),
    do:
      Base.url_encode64("#{DateTime.to_unix(l.ts, :millisecond)}:#{l.edge_request_id}",
        padding: false
      )

  defp query(opts, sql, params) do
    case Ket.Analytics.query({sql, params}, conn: Keyword.get(opts, :conn, :read)) do
      {:ok, %{rows: rows}} -> {:ok, rows}
      {:error, _} -> {:error, Error.new(:unavailable, "analytics store unavailable")}
    end
  catch
    :exit, _ -> {:error, Error.new(:unavailable, "analytics store unavailable")}
  end
end
