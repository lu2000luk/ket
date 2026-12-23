defmodule Ket.Peering.Federated do
  @moduledoc """
  Peers as federation sources of `obs.query` (21 §9.1): one source per environment that a `ket` integration with
  `otel_federated` reaches and whose share has traces, logs or metrics. Named like the integration when the share
  reaches one environment, else `<integration>/<project>/<env>` (slugs).

  Of several environments, those with the slug of the local one answer `sources: "all"`; without such a one all do.
  The others are asked when a query names them. The query runs on the peer (`peering.obs_query`), over its own data
  only, with the share's row filters and masking.
  """
  @behaviour Ket.Obs.Federation.Peers

  alias Ket.{Error, Integrations, Tenancy}
  alias Ket.Obs.Query
  alias Ket.Peering.{Peers, Remote}

  @signals ~w(traces logs metrics)

  @impl true
  def sources(target) do
    for %{row: %{kind: "ket", enabled: true} = i, overridden_by: nil} <- Integrations.list(target),
        "otel_federated" in (i.provides || []),
        %{hello: %{"share" => share} = hello} = peer <- [Peers.get(i.id)],
        signals = Enum.filter(@signals, &(&1 in (share["data_kinds"] || []))),
        signals != [],
        source <- of_env(i, hello["environments"] || [], target) do
      Map.merge(source, %{
        type: "peer",
        kind: "ket",
        signals: signals,
        status: if(peer.error, do: "failing", else: "ok"),
        error: peer.error,
        integration_id: i.id
      })
    end
  end

  @doc "The peers' environments whose events an insight can count, as `Ket.Integrations.Imports.sources/1` lists sources."
  @spec insight_sources(map()) :: [map()]
  def insight_sources(target) do
    for %{row: %{kind: "ket", enabled: true} = i, overridden_by: nil} <- Integrations.list(target),
        %{hello: %{"share" => share} = hello} = peer <- [Peers.get(i.id)],
        "events" in (share["data_kinds"] || []),
        envs = hello["environments"] || [],
        %{"id" => id} = e <- envs do
      %{
        source: "peer:#{i.id}/#{id}",
        name: name(i, e, envs),
        kind: "ket",
        aggregate_only: false,
        status: if(peer.error, do: "failing", else: "ok"),
        primary: false
      }
    end
  end

  defp of_env(i, envs, target) do
    # opened once, here in the caller: the queries run in other processes
    inst = Integrations.resolved(i, target.env_id)
    here = slug(target.env_id)
    same? = Enum.any?(envs, &(&1["slug"] == here))

    for %{"id" => id} = e <- envs do
      %{
        name: name(i, e, envs),
        default: not same? or e["slug"] == here,
        query: &ask(inst, id, &1)
      }
    end
  end

  defp name(i, _env, [_]), do: i.name
  defp name(i, e, _envs), do: "#{i.name}/#{e["project_slug"]}/#{e["slug"]}"

  defp slug(env_id) do
    case Tenancy.get_environment(env_id) do
      nil -> nil
      env -> env.slug
    end
  end

  defp ask({:error, %Error{message: msg}}, _env, _query), do: {:error, msg}

  defp ask({:ok, inst}, env, query) do
    body = %{env_id: env, shape: Query.shape(query), query: params(query)}

    case Remote.post(inst, "obs_query", body) do
      {:ok, %{"result" => %{} = result}} ->
        {:ok, result}

      {:ok, _} ->
        {:error, "the peer's answer was not a query result"}

      # `Ket.Obs.Federation` counts this as an answer without spans
      {:error, %Error{details: %{remote_code: "not_found"}}} when is_struct(query, Query.TraceGet) ->
        {:error, "trace not found"}

      {:error, %Error{message: msg}} ->
        {:error, msg}
    end
  end

  # the parameters `Ket.Obs.Query.new/2` takes: pairs and triples as lists
  defp params(query) do
    for {k, v} <- Map.from_struct(query), v != nil, into: %{}, do: {k, list(v)}
  end

  defp list(l) when is_list(l),
    do: Enum.map(l, fn v -> if is_tuple(v), do: Tuple.to_list(v), else: v end)

  defp list(v), do: v
end
