defmodule Ket.Peering.Scopes do
  @moduledoc """
  A share's own view of one environment in the analytics database (21 §9.1): `Ket.Analytics.Scope` built from the
  share's data kinds and row filters. `run/4` gives the connection options of its users (DuckDB: schemas) to a
  function, so whatever SQL runs there can only read what the share gives.

  An unfiltered kind gives all its tables, also the aggregates derived from it. A filtered one gives only the row
  table, with the filter in the row policy: an aggregate cannot be filtered after the fact. Tables whose rows are
  merged on read (`users`, `sessions`, crashes, AI requests, feedback) are left out when filtered, because a policy
  sees the parts before the merge; `peering.export` filters users after it.
  """
  alias Ket.Analytics.Scope
  alias Ket.{Error, Repo}
  alias Ket.Peering.{Filters, FilterSQL, Share, Shares}

  import Ecto.Query, only: [from: 2]

  # what each kind opens besides its row table (`Ket.Peering.Filters.tables/0`)
  @derived %{
    "events" =>
      ~w(user_event_counts flag_exposures heatmap_points revenue_events policy_assignments ad_spend
      group_activity event_hourly web_hourly imported_aggregates),
    "users" =>
      ~w(user_properties user_kv_changes user_devices user_platforms group_properties user_behavior_vectors),
    "cohorts" => ~w(cohort_members),
    "traces" => ~w(otel_traces),
    "metrics" => ~w(krm_samples krm_rollups krm_series)
  }
  @append_only ~w(events traces logs metrics request_traces)
  # codes of a server that lost the scope's users: CH unknown user, CH wrong password, Doris access denied
  @lost [192, 516, 1045]
  # CH not enough privileges, unknown table, unknown database; Doris command/table denied, unknown database/table
  @denied [497, 60, 81, 1142, 1044, 1049, 1051, 1146]

  @doc "The scope of `share` (a `Ket.Peering.Share` or an actor's `share`) in environment `env_id` (`env_…`)."
  @spec scope(map(), String.t()) :: {:ok, Scope.t()} | {:error, Error.t()}
  def scope(share, env_id) do
    with {:ok, tables} <- tables(share) do
      {:ok, uuid} = Ket.ID.decode(env_id, "env")

      {:ok,
       %{
         key: Scope.hash({share.id, env_id}),
         env_id: Ecto.UUID.load!(uuid),
         tables: Map.new(tables)
       }}
    end
  end

  @doc "`share` without its `users` filter: `peering.export` filters merged users itself, on the full table."
  @spec unfiltered_users(map()) :: map()
  def unfiltered_users(share),
    do: %{share | row_filters: Map.delete(share.row_filters, "users")}

  defp tables(share) do
    Enum.reduce_while(share.data_kinds, {:ok, []}, fn kind, {:ok, acc} ->
      case kind_tables(kind, share.row_filters[kind]) do
        {:ok, tables} -> {:cont, {:ok, tables ++ acc}}
        error -> {:halt, error}
      end
    end)
  end

  defp kind_tables(kind, nil) do
    own = List.wrap(Filters.tables()[kind])
    {:ok, for(t <- own ++ Map.get(@derived, kind, []), do: {t, nil})}
  end

  defp kind_tables(kind, src) when kind in @append_only do
    case FilterSQL.compile(kind, src) do
      {:ok, sql} ->
        {:ok, [{Filters.tables()[kind], sql}]}

      {:error, msg} ->
        {:error,
         Error.new(
           :forbidden,
           "the share's row filter of #{kind} does not run on this analytics backend: #{msg} (an admin of the sharing instance changes it with ket_shares.update)",
           %{reason: "row_filter"}
         )}
    end
  end

  defp kind_tables(_kind, _src), do: {:ok, []}

  @doc """
  Runs `fun` with the scope's credentials (`Ket.Analytics.scope_ensure/2`). A server that lost the users gets them
  again once. An error about a table outside the scope becomes `forbidden` with what the share gives.
  """
  @spec run(map(), String.t(), (Scope.creds() -> result), keyword()) ::
          result | {:error, Error.t()}
        when result: {:ok, term()} | {:error, Error.t()}
  def run(share, env_id, fun, opts \\ []) do
    with {:ok, scope} <- scope(share, env_id) do
      with {:error, e} <- again(attempt(scope, fun, opts), scope, fun, opts),
           do: {:error, explain(e, share)}
    end
  end

  defp again({:error, e} = result, scope, fun, opts) do
    if lost?(e) do
      Ket.Analytics.scope_forget(scope, opts)
      attempt(scope, fun, opts)
    else
      result
    end
  end

  defp again(result, _scope, _fun, _opts), do: result

  defp attempt(scope, fun, opts) do
    case Ket.Analytics.scope_ensure(scope, opts) do
      {:ok, creds} -> fun.(creds)
      {:error, %Error{} = e} -> {:error, e}
      {:error, e} -> {:error, Error.ch_unavailable(__MODULE__, e)}
    end
  end

  defp lost?(%Error{details: %{ch_code: c}}), do: c in @lost
  defp lost?(_), do: false

  defp explain(%Error{} = e, share) do
    if e.details[:ch_code] in @denied or missing?(e) do
      Error.new(
        :forbidden,
        "the query reads something the share does not give. " <> gives(share),
        %{
          reason: "data_kinds",
          data_kinds: share.data_kinds,
          filtered_kinds: Map.keys(share.row_filters)
        }
      )
    else
      e
    end
  end

  # DuckDB has no codes
  defp missing?(e),
    do:
      Ket.Analytics.name() == :duckdb and
        (e.details[:message] || e.message) =~ ~r/Table with name|Schema with name/

  defp gives(share) do
    filtered = Enum.filter(share.data_kinds, &is_map_key(share.row_filters, &1))

    "It gives: #{Enum.join(share.data_kinds, ", ")}" <>
      if(filtered == [],
        do: "",
        else: " (only some rows of #{Enum.join(filtered, ", ")}, without its aggregates)"
      )
  end

  @doc "Drops the database objects of shares that ended, lost an environment or changed their filters (hourly)."
  @spec sweep() :: :ok
  def sweep do
    keep =
      for share <- Repo.all(from(s in Share, where: is_nil(s.revoked_at))),
          not expired?(share),
          env <- Shares.environments(share),
          # the second is the one of an export of filtered users
          variant <- Enum.uniq([share, unfiltered_users(share)]),
          {:ok, scope} <- [scope(variant, env.id)],
          do: scope

    # an unreachable database is swept the next hour
    _ = Ket.Analytics.scope_sweep(keep)
    :ok
  end

  defp expired?(%{expires_at: nil}), do: false
  defp expired?(%{expires_at: at}), do: DateTime.before?(at, DateTime.utc_now())
end
