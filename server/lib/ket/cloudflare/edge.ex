defmodule Ket.Cloudflare.Edge do
  @moduledoc """
  Cloudflare's view of one request (28 §13.5, §14, #583): the `edge` of `request_traces.get` for a request with
  `edge_kind = 'cloudflare'`, and `cloudflare_edge.http_log`.

  Everything is read from what arrived already (nothing is fetched from Cloudflare): the `edge_http_logs` row of the ray
  id (Logpush `http_requests`, or the firewall event that ended the request), the firewall events of the ray id and the
  Worker's run (its spans, else its Workers Trace Event in `otel_logs`, else what the HTTP row says). Firewall and Trace
  Event rows are looked up within `KET_CLOUDFLARE_JOIN_WINDOW_S` of the request.
  """
  alias Ket.Error
  alias Ket.Railway.Edge, as: Stored
  alias Ket.Trace.Edge, as: Header
  alias Ket.Traces.{Read, Workers}

  @max_events 20
  @observability "https://dash.cloudflare.com/?to=/:account/workers-and-pages/observability"

  @doc """
  The `edge` of a kept request (`Ket.Traces.Read` summary and `spans`) of `env_id`, or nil when it did not come through
  Cloudflare. `opts`: `:conn`, `:mask_pii`.
  """
  @spec for_trace(String.t(), map(), [map()], keyword()) :: map() | nil
  def for_trace(env_id, %{edge_kind: "cloudflare", edge_request_id: id} = t, spans, opts)
      when is_binary(id) do
    log =
      case stored(env_id, id, opts) do
        {:ok, row} when is_list(row) -> Stored.view(row, opts)
        _ -> nil
      end

    edge(env_id, id, t.ts, log, spans, opts)
  end

  def for_trace(_env_id, _t, _spans, _opts), do: nil

  @doc """
  The Cloudflare side of a request of `env_id` by ray id (with or without the data center) or `req_` id. A ray id no
  kept request has still answers from its HTTP row (edge only). `not_found` says what sends those rows.
  """
  @spec http_log(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def http_log(env_id, id, opts) do
    with {:ok, nil} <- stored(env_id, id, opts),
         {:ok, %{trace: t, spans: spans}} <- Read.get(env_id, id, opts),
         %{} = edge <- for_trace(env_id, t, spans, opts) do
      {:ok, edge}
    else
      {:ok, row} ->
        log = Stored.view(row, opts)

        if log.edge_kind == "cloudflare",
          do: {:ok, edge(env_id, log.edge_request_id, log.ts, log, [], opts)},
          else: not_found(id)

      {:error, %Error{code: :not_found}} ->
        not_found(id)

      {:error, _} = e ->
        e

      nil ->
        not_found(id)
    end
  end

  defp not_found(id),
    do:
      {:error,
       Error.new(
         :not_found,
         "Nothing from Cloudflare is stored for #{id}. HTTP rows come from a Logpush job of the http_requests " <>
           "dataset (cloudflare_logpush.create) and expire with the request trace TTL."
       )}

  # rows carry the ray id without its data center, `cf-ray` has it
  defp stored(env_id, id, opts) do
    case Header.ray(id) do
      {ray, _colo} -> Stored.stored(env_id, ray, opts)
      nil -> Stored.stored(env_id, id, opts)
    end
  end

  defp edge(env_id, ray, ts, log, spans, opts) do
    {security, invocation} = events(env_id, ray, ts, opts)
    worker = span_worker(spans) || invocation || log_worker(log)

    %{
      source: "cloudflare",
      available: log != nil,
      http_log: log,
      spans_imported: 0,
      fetched_at: nil,
      console_url: console_url(log, security, worker),
      security: security,
      worker: worker
    }
  end

  @doc """
  "Open in Cloudflare": the Security Events of the zone when a rule acted, else Workers Observability for a Worker's
  request, else the zone's events. Neither page takes a ray id in its URL (it is searched there), and `:account` makes
  the dashboard ask which account.
  """
  @spec console_url(map() | nil, [map()], map() | nil) :: String.t()
  def console_url(log, security, worker) do
    cf = (log && log.cloudflare) || %{}

    if worker != nil and security == [] and cf[:security_action] == nil do
      @observability
    else
      zone = if z = cf[:zone], do: URI.encode(z, &URI.char_unreserved?/1), else: ":zone"
      "https://dash.cloudflare.com/?to=/:account/#{zone}/security/analytics/events"
    end
  end

  # --- firewall events and Workers Trace Events of the ray ----------------------------------------------------------

  @doc false
  def events_sql do
    """
    SELECT toUnixTimestamp64Milli(ts), event_name, attrs FROM otel_logs
    WHERE env_id = {env:UUID} AND source = 'cloudflare:logpush'
      AND event_name IN ('cloudflare.firewall_events', 'cloudflare.invocation')
      AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts <= fromUnixTimestamp64Milli({to:Int64}, 'UTC')
      AND #{Ket.Analytics.dialect().json_text("attrs", ["cloudflare.ray_id"])} IN {rays:Array(String)}
    ORDER BY ts DESC LIMIT {max:UInt32}
    """
  end

  # a nicety next to the HTTP row: a failed read leaves them out
  defp events(env_id, ray, ts, opts) do
    at = DateTime.to_unix(ts, :millisecond)

    params = %{
      "env" => uuid(env_id),
      "rays" => Workers.forms(ray),
      "from" => at - Workers.window_ms(),
      "to" => at + Workers.window_ms(),
      "max" => @max_events
    }

    rows =
      case Ket.Analytics.query({events_sql(), params}, conn: Keyword.get(opts, :conn, :read)) do
        {:ok, %{rows: rows}} -> rows
        {:error, _} -> []
      end

    rows = for [ms, event, attrs] <- rows, do: {event, int(ms), decode(attrs)}

    {for({"cloudflare.firewall_events", ms, a} <- rows, do: security(ms, a)),
     Enum.find_value(rows, fn
       {"cloudflare.invocation", _, a} -> worker(a)
       _ -> nil
     end)}
  catch
    :exit, _ -> {[], nil}
  end

  defp security(ms, a),
    do: %{
      ts: DateTime.from_unix!(ms, :millisecond),
      action: to_string(a["cloudflare.Action"]),
      source: str(a["cloudflare.Source"]),
      rule_id: str(a["cloudflare.RuleID"]),
      rule: str(a["cloudflare.Description"])
    }

  # --- the Worker's run ---------------------------------------------------------------------------------------------

  # the span with the outcome is the invocation's; the newest, for a Worker behind a Worker
  defp span_worker(spans) do
    spans
    |> Enum.filter(
      &(&1.attributes["ket.source"] == "cloudflare" and &1.attributes["cloudflare.outcome"])
    )
    |> List.last()
    |> case do
      nil -> nil
      s -> worker(s.attributes)
    end
  end

  defp worker(a),
    do: %{
      script: str(a["cloudflare.script_name"]) || str(a["service.name"]),
      outcome: str(a["cloudflare.outcome"]),
      cpu_ms: num(a["cloudflare.cpu_time_ms"]),
      wall_ms: num(a["cloudflare.wall_time_ms"])
    }

  defp log_worker(%{cloudflare: %{} = cf}) do
    if cf.worker_script || cf.worker_status,
      do: %{
        script: cf.worker_script,
        outcome: cf.worker_status,
        cpu_ms: cf.worker_cpu_ms,
        wall_ms: cf.worker_wall_ms
      }
  end

  defp log_worker(_), do: nil

  # --- values -------------------------------------------------------------------------------------------------------

  defp uuid(env_id) do
    {:ok, bin} = Ket.ID.decode(env_id, "env")
    Ecto.UUID.cast!(bin)
  end

  defp decode(s) do
    case Jason.decode(s || "") do
      {:ok, %{} = m} -> m
      _ -> %{}
    end
  end

  defp str(v) when is_binary(v) and v != "", do: v
  defp str(_), do: nil

  # an attribute is what the sender wrote: a number, or its text
  defp num(n) when is_number(n), do: n

  defp num(s) when is_binary(s) do
    case Float.parse(s) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp num(_), do: nil

  defp int(n) when is_integer(n), do: n
  defp int(s) when is_binary(s), do: String.to_integer(s)
end
