defmodule KetWeb.LiveMetrics do
  @moduledoc """
  Live metric streams over SSE (26 §16.1, #558; Op `live_metrics.stream`): `GET /api/v1/environments/:env_id/live/
  metrics?subs=<JSON [{id, source, metric, matchers?, by?, agg?}]>[&step_s=5][&window_s=900][&status=true]` with
  `authorization: Bearer <member token | key>` or the dashboard's `ket_session` cookie (an `EventSource` cannot set
  headers).

      retry: 2000

      event: backfill
      data: {"id":"cpu","step_s":5,"series":[{"labels":{"monitor":"krm_…"},"points":[[1795000000000,0.42]]}]}

      event: points
      data: {"tiles":[{"id":"cpu","series":[{"labels":{"monitor":"krm_…"},"points":[[1795000005000,0.47]]}]}]}

      event: status
      data: {"monitor_id":"krm_…","name":"web-1","from":"online","to":"offline","reason":null}

      : ping

  - Authz is the Op (`analytics:read`), run at connect and again on every heartbeat (25 s); a failed re-check sends
    `event: error` (`{"code","message"}`) and ends.
  - On join each subscription is backfilled over the last `window_s` through Op `obs.tile` (the same reader a
    non-live tile uses; raw points or 1 m rollups by the step), then `Ket.Live` folds new points on every node and
    this process merges the partials of all nodes. Every `step_s` it sends the buckets that changed since the
    previous frame; a client replaces a point of the same timestamp. The client holds the history, so this process
    keeps only the buckets of the last 120 s (late partials; older ones are dropped) and at most
    500 groups per subscription and bucket; a frame of a tile that lost groups carries `truncated: true`.
  - Subscriptions with equal specs share one `Ket.Live` group; tiles that differ only by aggregation are drawn
    from the same partials.

  Config `config :ket, #{inspect(__MODULE__)}`: `heartbeat_ms`.
  """
  import Plug.Conn

  alias Ket.{Error, Live, Ops}
  alias Ket.Live.Agg
  alias KetWeb.{EventsTail, OpsRouter, Problem}

  @defaults [heartbeat_ms: 25_000]
  # late partials still merge into a bucket this young; the client keeps the rest of the window
  @keep_ms 120_000
  @max_groups 500
  @timers [:ket_live_frame, :ket_live_heartbeat]

  defp config(name),
    do: Keyword.get(Application.get_env(:ket, __MODULE__, []), name, @defaults[name])

  @doc "Serves the stream for `env_id` (see the moduledoc)."
  @spec call(Plug.Conn.t(), String.t(), String.t() | nil) :: Plug.Conn.t()
  def call(conn, env_id, request_id) do
    conn = fetch_query_params(conn)

    params =
      conn.query_params
      |> json_param("subs")
      |> int_param("step_s")
      |> int_param("window_s")
      |> Map.update("status", nil, &(&1 in ["true", "1"]))
      |> Map.reject(fn {_, v} -> is_nil(v) end)
      |> Map.put("env_id", env_id)

    with {:ok, actor} <- EventsTail.actor(conn, request_id, env_id),
         {:ok, plan} <- Ops.run("live_metrics.stream", actor, params, OpsRouter.audit_opts(conn)),
         {:ok, groups} <- subscribe(plan) do
      if plan.status, do: Phoenix.PubSub.subscribe(Ket.PubSub, "krm:env:" <> plan.env_id)

      stream(conn, %{
        actor: actor,
        params: params,
        plan: plan,
        groups: groups,
        buckets: Map.new(groups, fn {g, _tiles} -> {g, %{}} end),
        dirty: %{},
        truncated: MapSet.new()
      })
    else
      {:error, %Error{} = e} -> Problem.send(conn, e)
    end
  end

  # `subs` travels as JSON text in the query; anything that does not parse is left for the Op to reject
  defp json_param(q, key) do
    with %{^key => v} when is_binary(v) <- q,
         {:ok, decoded} <- Jason.decode(v) do
      Map.put(q, key, decoded)
    else
      _ -> q
    end
  end

  # a number typed in the query string; anything else is left for the Op to reject
  defp int_param(q, key) do
    with %{^key => v} when is_binary(v) <- q,
         {n, ""} <- Integer.parse(v) do
      Map.put(q, key, n)
    else
      _ -> q
    end
  end

  # one group per distinct spec: `%{group => [%{id, agg, sub}]}`
  defp subscribe(plan) do
    plan.subs
    |> Enum.group_by(&{&1.source, &1.metric, &1.spec})
    |> Enum.reduce_while({:ok, %{}}, fn {_key, [sub | _] = subs}, {:ok, acc} ->
      case Live.subscribe(plan.env_id, sub) do
        {:ok, group} ->
          {:cont, {:ok, Map.put(acc, group, Enum.map(subs, &%{id: &1.id, agg: &1.agg, sub: &1}))}}

        err ->
          Enum.each(Map.keys(acc), &Live.unsubscribe/1)
          {:halt, err}
      end
    end)
  end

  defp stream(conn, st) do
    conn =
      conn
      |> put_resp_content_type("text/event-stream")
      |> put_resp_header("cache-control", "no-cache")
      |> send_chunked(200)

    timer(:ket_live_heartbeat, config(:heartbeat_ms))
    timer(:ket_live_frame, st.plan.step_s * 1000)

    conn =
      with {:ok, conn} <- chunk(conn, "retry: 2000\n\n"),
           {:ok, conn} <- backfill(conn, st) do
        loop(conn, st)
      else
        {:error, _} -> conn
      end

    Enum.each(Map.keys(st.groups), &Live.unsubscribe/1)
    if st.plan.status, do: Phoenix.PubSub.unsubscribe(Ket.PubSub, "krm:env:" <> st.plan.env_id)
    drain()
    conn
  end

  defp backfill(conn, st) do
    to = System.os_time(:millisecond)
    from = to - st.plan.window_s * 1000

    st.plan.subs
    |> Enum.reduce_while({:ok, conn}, fn sub, {:ok, conn} ->
      frame = %{id: sub.id, step_s: st.plan.step_s, series: stored(conn, st, sub, from, to)}

      case chunk(conn, ["event: backfill\ndata: ", Jason.encode!(frame), "\n\n"]) do
        {:ok, conn} -> {:cont, {:ok, conn}}
        err -> {:halt, err}
      end
    end)
  end

  # the stored series through the tile reader; a failed read backfills nothing (live points still come)
  defp stored(conn, st, sub, from, to) do
    config =
      %{
        "name" => sub.metric,
        "matchers" => raw_matchers(sub.spec.matchers),
        "aggregation" => sub.agg,
        "by" => sub.spec.by
      }
      |> Map.merge(if sub.source == "krm", do: %{"signal" => "krm"}, else: %{"source" => "local"})

    input = %{
      "env_id" => st.plan.env_id,
      "type" => "metric",
      "config" => config,
      "from_ms" => from,
      "to_ms" => to,
      "step_s" => st.plan.step_s
    }

    case Ops.run("obs.tile", st.actor, input, OpsRouter.audit_opts(conn)) do
      {:ok, %{result: %{"series" => series}}} -> series
      _ -> []
    end
  end

  defp raw_matchers(ms) do
    for {l, kind, values} <- ms do
      case {kind, values} do
        {:in, [v]} -> [l, "=", v]
        {:not_in, [v]} -> [l, "!=", v]
        {:in, vs} -> [l, "=~", Enum.join(vs, "|")]
        {:not_in, vs} -> [l, "!~", Enum.join(vs, "|")]
      end
    end
  end

  defp loop(conn, st) do
    receive do
      {:ket_live, group, deltas} when is_map_key(st.groups, group) ->
        loop(conn, merge(st, group, deltas))

      :ket_live_frame ->
        timer(:ket_live_frame, st.plan.step_s * 1000)
        {frame, st} = frame(st)

        if frame == [],
          do: loop(conn, st),
          else: send_or_stop(conn, st, event("points", %{tiles: frame}), false)

      {:krm_status, change} ->
        send_or_stop(conn, st, event("status", status(change)), false)

      :ket_live_heartbeat ->
        timer(:ket_live_heartbeat, config(:heartbeat_ms))

        case recheck(conn, st) do
          {:ok, _} ->
            send_or_stop(conn, st, ": ping\n\n", false)

          {:error, e} ->
            send_or_stop(conn, st, event("error", %{code: e.code, message: e.message}), true)
        end

      # Bandit's own messages (HTTP/2 window updates, `:plug_conn` notices) stay for Bandit's selective receives
      other
      when not (is_tuple(other) and tuple_size(other) == 2 and
                    elem(other, 0) in [:bandit, :plug_conn]) ->
        loop(conn, st)
    end
  end

  # the heartbeat re-check: the caller still authenticates and still may read the env
  defp recheck(conn, st) do
    with {:ok, actor} <- EventsTail.actor(conn, nil, st.plan.env_id),
         do: Ops.run("live_metrics.stream", actor, st.params, OpsRouter.audit_opts(conn))
  end

  defp merge(st, group, deltas) do
    deltas = Map.reject(deltas, fn {b, _} -> b < cutoff(st) end)
    {buckets, dropped?} = capped_merge(st.buckets[group], deltas)

    %{
      st
      | buckets: Map.put(st.buckets, group, buckets),
        dirty:
          Map.update(
            st.dirty,
            group,
            MapSet.new(Map.keys(deltas)),
            &MapSet.union(&1, MapSet.new(Map.keys(deltas)))
          ),
        truncated: if(dropped?, do: MapSet.put(st.truncated, group), else: st.truncated)
    }
  end

  defp cutoff(st),
    do: System.os_time(:millisecond) - min(@keep_ms, st.plan.window_s * 1000)

  # Agg.merge_deltas, but a bucket takes no new group past @max_groups
  defp capped_merge(buckets, deltas) do
    Enum.reduce(deltas, {buckets, false}, fn {b, gs}, {acc, dropped?} ->
      {merged, d} = Enum.reduce(gs, {Map.get(acc, b, %{}), dropped?}, &merge_group/2)
      {Map.put(acc, b, merged), d}
    end)
  end

  defp merge_group({g, p}, {m, dropped?}) do
    cond do
      is_map_key(m, g) -> {Map.update!(m, g, &Agg.merge(&1, p)), dropped?}
      map_size(m) < @max_groups -> {Map.put(m, g, p), dropped?}
      true -> {m, true}
    end
  end

  # the changed buckets of every tile, then the buckets past the late-partial horizon dropped
  defp frame(st) do
    tiles =
      for {group, dirty} <- st.dirty, %{id: id, agg: agg} <- st.groups[group] do
        tile = %{id: id, series: Agg.series(st.buckets[group], agg, dirty)}
        if MapSet.member?(st.truncated, group), do: Map.put(tile, :truncated, true), else: tile
      end

    oldest = cutoff(st)

    buckets =
      Map.new(st.buckets, fn {g, bs} -> {g, Map.reject(bs, fn {b, _} -> b < oldest end)} end)

    {Enum.sort_by(tiles, & &1.id), %{st | buckets: buckets, dirty: %{}}}
  end

  defp status(change),
    do: Map.take(change, [:monitor_id, :name, :from, :to, :reason])

  defp event(name, data), do: ["event: ", name, "\ndata: ", Jason.encode!(data), "\n\n"]

  defp send_or_stop(conn, st, data, stop?) do
    case chunk(conn, data) do
      {:ok, conn} when not stop? -> loop(conn, st)
      {:ok, conn} -> conn
      {:error, _} -> conn
    end
  end

  # the refs stay in the process dictionary so the stream can cancel them before its process serves another request
  defp timer(msg, ms) do
    ref = Process.send_after(self(), msg, ms)
    Process.put(msg, ref)
    ref
  end

  # keep-alive: the next request on this process must not see this stream's timers or partials
  defp drain do
    for msg <- @timers, ref = Process.delete(msg), do: Process.cancel_timer(ref)
    flush_mailbox()
  end

  defp flush_mailbox do
    receive do
      {:ket_live, _, _} -> flush_mailbox()
      {:krm_status, _} -> flush_mailbox()
      msg when msg in @timers -> flush_mailbox()
    after
      0 -> :ok
    end
  end
end
