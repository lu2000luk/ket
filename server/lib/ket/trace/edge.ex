defmodule Ket.Trace.Edge do
  @moduledoc """
  The edge a request came through and the node that served it (27 §9, 28 §13.1, R-46, R-47, #566, #583), for the root span, the
  `request_traces` edge columns and the tail decision variables (13 §16.2).

  `read/3` trusts edge headers only when the proxy resolution (`Ket.Proxy.resolve/2`) put the socket peer in the
  ranges of a preset that owns them: `railway` (every non-private peer, 27 §9.1), so a service on the project's
  private network cannot forge them, and `cloudflare` (its published ranges), which wins when a peer is in both. From
  Railway's edge: `X-Railway-Request-Id` (1 to 128 characters of
  `A-Za-z0-9._:-`, else dropped), `X-Railway-Edge` (the edge's region: `railway/<region>` is normalized to
  `<region>`, other values of `A-Za-z0-9._/-` kept as sent, at most 64 bytes) and `X-Request-Start` (Unix time at
  the edge in ms; seconds, microseconds and a `t=` prefix are accepted too), which gives the edge queue time: Ket's
  root start minus the edge start, clamped to 0..15 min, a negative raw value (clock skew) stored as 0 with
  `ket.edge.skew`. Nothing is recorded unless the request id or the edge header is valid.

  The node facts (`RAILWAY_REPLICA_ID`, `RAILWAY_REPLICA_REGION`, `RAILWAY_DEPLOYMENT_ID` of `Ket.Railway.Env`) are
  recorded on every request of a node on Railway, through the edge or not; they are empty elsewhere.

  From Cloudflare: `CF-Ray` (16 hex digits and an optional `-<data center>`; the request id as sent, the data center
  as the region), `CF-Worker` (the zone of the Worker that made the subrequest) and `X-Request-Start` when a transform
  rule of the zone adds it. Another edge adds a clause to `read/3` for its own preset and `edge_kind`.

  `ket-edge-ray` (`caller_ray/1`) is what a Worker using `@ket/js/edge` says about itself, from any peer: a claim, so it
  becomes a link (`cloudflare_ray`) and never one of the edge fields.
  """

  @max_queue_us 900_000_000
  # {values below, factor to µs}: seconds, milliseconds, microseconds, nanoseconds
  @units [{1.0e11, 1_000_000}, {1.0e14, 1000}, {1.0e17, 1}, {1.0e20, 0.001}]
  @request_id ~r/\A[A-Za-z0-9._:-]{1,128}\z/
  # https://developers.cloudflare.com/fundamentals/reference/http-headers/#cf-ray
  @ray ~r/\A([0-9a-f]{16})(?:-([A-Z]{3,4}))?\z/
  @worker ~r/\A[A-Za-z0-9._-]{1,253}\z/
  @region ~r/\A[A-Za-z0-9._\/-]{1,64}\z/

  @typedoc "What an edge said about one request."
  @type t :: %{
          required(:edge_kind) => String.t(),
          required(:edge_request_id) => String.t(),
          required(:edge_region) => String.t(),
          required(:edge_queue_us) => non_neg_integer(),
          required(:skew) => boolean(),
          required(:queue?) => boolean(),
          optional(:worker) => String.t()
        }

  @doc """
  The edge of a request from its proxy `presets` (the presets whose ranges hold the peer), its headers
  (`[{lowercase name, value}]`) and Ket's root start (`start_unix_ns`), or nil (no trusted edge).
  """
  @spec read([String.t()], [{String.t(), String.t()}], integer()) :: t() | nil
  def read(presets, headers, start_unix_ns) do
    ("cloudflare" in presets && cloudflare(headers, start_unix_ns)) ||
      ("railway" in presets && railway(headers, start_unix_ns)) || nil
  end

  @doc "A Cloudflare ray id as `{its 16 digits, the data center or \"\"}`, or nil when `id` is none."
  @spec ray(term()) :: {String.t(), String.t()} | nil
  def ray(id) when is_binary(id) do
    case Regex.run(@ray, id) do
      [_, ray] -> {ray, ""}
      [_, ray, colo] -> {ray, colo}
      nil -> nil
    end
  end

  def ray(_), do: nil

  @doc "The ray id a Worker sent about its own invocation (`ket-edge-ray`, 28 §13.3), or nil."
  @spec caller_ray([{String.t(), String.t()}]) :: String.t() | nil
  def caller_ray(headers) do
    v = header(headers, "ket-edge-ray")
    if ray(v), do: v
  end

  defp cloudflare(headers, start_unix_ns) do
    id = header(headers, "cf-ray")

    with {_, colo} <- ray(id) do
      {queue, skew, queue?} = queue(header(headers, "x-request-start"), start_unix_ns)
      worker = header(headers, "cf-worker")

      %{
        edge_kind: "cloudflare",
        edge_request_id: id,
        edge_region: colo,
        edge_queue_us: queue,
        skew: skew,
        queue?: queue?,
        worker: if(worker && Regex.match?(@worker, worker), do: worker, else: "")
      }
    end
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

  @doc "The root span attributes (27 §9.2, 28 §13.1): `railway.*`, `cloudflare.*`, `ket.edge.queue_us` / `.skew`."
  @spec attrs(t() | nil) :: map()
  def attrs(edge) do
    c = columns(edge)

    base =
      edge
      |> edge_attrs()
      |> Map.merge(%{
        "railway.replica_id" => c.replica_id,
        "railway.region" => c.replica_region,
        "railway.deployment_id" => c.deployment_id
      })
      |> Map.reject(fn {_, v} -> v == "" end)

    case edge do
      %{queue?: true, skew: skew} ->
        Map.merge(base, %{"ket.edge.queue_us" => edge.edge_queue_us})
        |> Map.merge(if skew, do: %{"ket.edge.skew" => true}, else: %{})

      _ ->
        base
    end
  end

  defp edge_attrs(%{edge_kind: "cloudflare"} = e),
    do: %{
      "cloudflare.ray_id" => e.edge_request_id,
      "cloudflare.colo" => e.edge_region,
      "cloudflare.worker" => Map.get(e, :worker, "")
    }

  defp edge_attrs(%{} = e),
    do: %{"railway.request_id" => e.edge_request_id, "railway.edge" => e.edge_region}

  defp edge_attrs(nil), do: %{}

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
