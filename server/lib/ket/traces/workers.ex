defmodule Ket.Traces.Workers do
  @moduledoc """
  The Cloudflare Worker spans of a request trace (28 §13.5, #583): rows of `otel_spans` that arrived through a
  `cloudflare` destination (`source`), joined when the trace is read:

    1. by trace id, which `Ket.Traces.Read` reads together with Ket's own spans (a Worker that propagated its
       `traceparent` is the parent of Ket's root);
    2. else by ray id, the `cloudflare.ray_id` attribute, within `KET_CLOUDFLARE_JOIN_WINDOW_S` of the request: the
       request's own ray and the one its caller's Worker sent (`ket-edge-ray`, link `cloudflare_ray`);
    3. else by the `ParentRayID` of the request's stored HTTP row, for a Worker without the header.

  A ray id is stored with or without its data center, so both forms are looked up.
  """
  require Logger

  alias Ket.Trace.Edge

  @sources ~w(cloudflare cloudflare:tail)

  @doc "Whether a span's `source` is a Cloudflare destination."
  @spec source?(term()) :: boolean()
  def source?(source), do: source in @sources

  @doc "The condition for spans of a Cloudflare destination."
  @spec source_cond() :: String.t()
  def source_cond, do: "source IN (#{Enum.map_join(@sources, ", ", &"'#{&1}'")})"

  @doc "How far a Worker's spans may start from the request they are joined to by ray id."
  @spec window_ms() :: pos_integer()
  def window_ms,
    do: Keyword.get(Application.get_env(:ket, :boot, []), :cloudflare_join_window_s, 120) * 1000

  @doc "The ray ids a kept request names, in every form a row may have: its own, then its caller's Worker's."
  @spec rays(map()) :: [String.t()]
  def rays(trace) do
    own = if trace.edge_kind == "cloudflare", do: [trace.edge_request_id], else: []
    linked = for "cloudflare_ray:" <> ray <- trace.links, do: ray
    (own ++ linked) |> Enum.flat_map(&forms/1) |> Enum.uniq()
  end

  @doc "`id` with and without its data center; `[]` when it is no ray id."
  @spec forms(term()) :: [String.t()]
  def forms(id) do
    case Edge.ray(id) do
      {ray, ""} -> [ray]
      {ray, _colo} -> [ray, id]
      nil -> []
    end
  end

  @doc false
  def spans_sql(columns) do
    """
    SELECT #{columns}
    FROM otel_spans
    WHERE env_id = {env:UUID} AND #{source_cond()}
      AND ts >= fromUnixTimestamp64Milli({w_from:Int64}, 'UTC') AND ts <= fromUnixTimestamp64Milli({w_to:Int64}, 'UTC')
      AND #{Ket.Analytics.dialect().json_text("attrs", ["cloudflare.ray_id"])} IN {rays:Array(String)}
    ORDER BY start_ns LIMIT {max:UInt32}
    """
  end

  @doc false
  def parent_sql do
    """
    SELECT response_details FROM edge_http_logs
    WHERE env_id = {env:UUID} AND edge_kind = 'cloudflare' AND edge_request_id IN {rays:Array(String)}
    ORDER BY ts DESC LIMIT 1
    """
  end

  @doc """
  The Worker span rows (`columns`) of `trace` by ray id, through `query` (`fun.(sql, params)`), with `params` naming the
  env and the row limit. A failed read is logged and leaves the Worker out: the request's own spans still show.
  """
  @spec by_ray(map(), String.t(), map(), (String.t(), map() -> {:ok, [list()]} | {:error, term()})) ::
          [list()]
  def by_ray(trace, columns, params, query) do
    start = DateTime.to_unix(trace.ts, :millisecond)

    params =
      Map.merge(params, %{
        "w_from" => start - window_ms(),
        "w_to" => start + div(trace.duration_us, 1000) + window_ms()
      })

    read = fn
      [] -> {:ok, []}
      rays -> query.(spans_sql(columns), Map.put(params, "rays", rays))
    end

    with {:ok, []} <- read.(rays(trace)),
         {:ok, parents} <- parents(trace, params, query) do
      read.(parents)
    end
    |> case do
      {:ok, rows} ->
        rows

      {:error, e} ->
        Logger.warning(
          "request #{trace.request_id} is shown without its Cloudflare Worker spans, their read failed: " <>
            "#{message(e)}. Reload the request; if it keeps failing, lower KET_CLOUDFLARE_JOIN_WINDOW_S."
        )

        []
    end
  end

  defp message(%Ket.Error{message: m}), do: m
  defp message(e), do: inspect(e)

  defp parents(%{edge_kind: "cloudflare", edge_request_id: id}, params, query) do
    with [_ | _] = rays <- forms(id),
         {:ok, [[details]]} <- query.(parent_sql(), %{"env" => params["env"], "rays" => rays}),
         {:ok, %{"parent_ray_id" => parent}} <- Jason.decode(details) do
      {:ok, forms(parent)}
    else
      {:error, %Ket.Error{}} = e -> e
      _ -> {:ok, []}
    end
  end

  defp parents(_trace, _params, _query), do: {:ok, []}
end
