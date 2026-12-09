defmodule Ket.Trace.Edge do
  @moduledoc """
  The edge a request came through and the node that served it (27 §9, R-46, #566), for the root span, the
  `request_traces` edge columns and the tail decision variables (13 §16.2).

  `read/3` trusts edge headers only when the proxy resolution (`Ket.Proxy.resolve/2`) put the socket peer in the
  ranges of a preset that owns them: `railway` (every non-private peer, 27 §9.1), so a service on the project's
  private network cannot forge them. From Railway's edge: `X-Railway-Request-Id` (1 to 128 characters of
  `A-Za-z0-9._:-`, else dropped), `X-Railway-Edge` (the edge's region: `railway/<region>` is normalized to
  `<region>`, other values of `A-Za-z0-9._/-` kept as sent, at most 64 bytes) and `X-Request-Start` (Unix time at
  the edge in ms; seconds, microseconds and a `t=` prefix are accepted too), which gives the edge queue time: Ket's
  root start minus the edge start, clamped to 0..15 min, a negative raw value (clock skew) stored as 0 with
  `ket.edge.skew`. Nothing is recorded unless the request id or the edge header is valid.

  The node facts (`RAILWAY_REPLICA_ID`, `RAILWAY_REPLICA_REGION`, `RAILWAY_DEPLOYMENT_ID` of `Ket.Railway.Env`) are
  recorded on every request of a node on Railway, through the edge or not; they are empty elsewhere.

  As built: other edges (Cloudflare's `cf-ray`, 28 §13, #583) add a clause to `read/3` for their own preset and
  fill the same fields with their own `edge_kind`.
  """

  @max_queue_us 900_000_000
  # {values below, factor to µs}: seconds, milliseconds, microseconds, nanoseconds
  @units [{1.0e11, 1_000_000}, {1.0e14, 1000}, {1.0e17, 1}, {1.0e20, 0.001}]
  @request_id ~r/\A[A-Za-z0-9._:-]{1,128}\z/
  @region ~r/\A[A-Za-z0-9._\/-]{1,64}\z/

  @typedoc "What an edge said about one request."
  @type t :: %{
          edge_kind: String.t(),
          edge_request_id: String.t(),
          edge_region: String.t(),
          edge_queue_us: non_neg_integer(),
          skew: boolean(),
          queue?: boolean()
        }

  @doc """
  The edge of a request from its proxy `presets` (the presets whose ranges hold the peer), its headers
  (`[{lowercase name, value}]`) and Ket's root start (`start_unix_ns`), or nil (no trusted edge).
  """
  @spec read([String.t()], [{String.t(), String.t()}], integer()) :: t() | nil
  def read(presets, headers, start_unix_ns) do
    if "railway" in presets, do: railway(headers, start_unix_ns)
  end

  defp railway(headers, start_unix_ns) do
    rid = header(headers, "x-railway-request-id")
    rid = if rid && Regex.match?(@request_id, rid), do: rid, else: ""
    region = region(header(headers, "x-railway-edge"))

    if rid == "" and region == "" do
      nil
    else
      {queue, skew, queue?} = queue(header(headers, "x-request-start"), start_unix_ns)

      %{
        edge_kind: "railway",
        edge_request_id: rid,
        edge_region: region,
        edge_queue_us: queue,
        skew: skew,
        queue?: queue?
      }
    end
  end

  defp region(nil), do: ""

  defp region(v) do
    v = String.trim(v)

    cond do
      not Regex.match?(@region, v) ->
        ""

      String.starts_with?(v, "railway/") and byte_size(v) > 8 ->
        binary_part(v, 8, byte_size(v) - 8)

      true ->
        v
    end
  end

  @doc false
  # {queue µs clamped to 0..15 min, skew?, a start time was sent?}
  def queue(nil, _start_unix_ns), do: {0, false, false}

  def queue(v, start_unix_ns) do
    case start_us(v) do
      nil ->
        {0, false, false}

      edge_us ->
        raw = div(start_unix_ns, 1000) - edge_us
        {raw |> max(0) |> min(@max_queue_us), raw < 0, true}
    end
  end

  # the edge's start in Unix µs: by magnitude seconds, milliseconds (Railway), microseconds or nanoseconds
  defp start_us(v) do
    v = v |> String.trim() |> String.replace_prefix("t=", "")

    with {n, ""} when n > 0 <- Float.parse(v),
         {_below, to_us} <- Enum.find(@units, fn {below, _} -> n < below end) do
      round(n * to_us)
    else
      _ -> nil
    end
  end

  @doc "This node's facts on Railway (`replica_id`, `replica_region`, `deployment_id`), empty strings elsewhere."
  @spec node_facts() :: %{
          replica_id: String.t(),
          replica_region: String.t(),
          deployment_id: String.t()
        }
  def node_facts do
    e = Application.get_env(:ket, Ket.Railway, [])[:env] || %{}

    %{
      replica_id: e[:replica_id] || "",
      replica_region: e[:region] || "",
      deployment_id: e[:deployment_id] || ""
    }
  end

  @doc "The seven `request_traces` edge columns of a request whose edge is `edge` (`read/3`, nil: none)."
  @spec columns(t() | nil) :: map()
  def columns(edge) do
    e = edge || %{edge_kind: "", edge_request_id: "", edge_region: "", edge_queue_us: 0}

    Map.merge(
      Map.take(e, [:edge_kind, :edge_request_id, :edge_region, :edge_queue_us]),
      node_facts()
    )
  end

  @doc """
  The 13 §16.2 decision variables: `edge.kind`, `edge.region` and `edge.queue_ms` through an edge, `replica.id` and
  `replica.region` on Railway; absent ones are left out (null in an expression).
  """
  @spec vars(t() | nil) :: map()
  def vars(edge) do
    c = columns(edge)

    %{
      "edge.kind" => c.edge_kind,
      "edge.region" => c.edge_region,
      "replica.id" => c.replica_id,
      "replica.region" => c.replica_region
    }
    |> Map.reject(fn {_, v} -> v == "" end)
    |> Map.merge(
      if edge && edge.queue?, do: %{"edge.queue_ms" => div(edge.edge_queue_us, 1000)}, else: %{}
    )
  end

  @doc "The root span attributes (27 §9.2): `railway.*` and `ket.edge.queue_us` / `ket.edge.skew`."
  @spec attrs(t() | nil) :: map()
  def attrs(edge) do
    c = columns(edge)

    base =
      %{
        "railway.request_id" => c.edge_request_id,
        "railway.edge" => c.edge_region,
        "railway.replica_id" => c.replica_id,
        "railway.region" => c.replica_region,
        "railway.deployment_id" => c.deployment_id
      }
      |> Map.reject(fn {_, v} -> v == "" end)

    case edge do
      %{queue?: true, skew: skew} ->
        Map.merge(base, %{"ket.edge.queue_us" => edge.edge_queue_us})
        |> Map.merge(if skew, do: %{"ket.edge.skew" => true}, else: %{})

      _ ->
        base
    end
  end

  @doc """
  Resource attributes of Ket's spans on Railway: `ket.platform = "railway"` (OpenTelemetry's `cloud.provider` has
  no Railway value) and `cloud.region`; none elsewhere.
  """
  @spec resource() :: [{String.t(), String.t()}]
  def resource do
    case Application.get_env(:ket, Ket.Railway, [])[:env] do
      %{} = e ->
        [{"ket.platform", "railway"}] ++
          if(e[:region], do: [{"cloud.region", e[:region]}], else: [])

      _ ->
        []
    end
  end

  defp header(headers, name) do
    case List.keyfind(headers, name, 0) do
      {_, v} -> v
      nil -> nil
    end
  end
end
