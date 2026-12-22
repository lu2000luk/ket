defmodule KetWeb.ScratchStream do
  @moduledoc """
  The live events of a scratch run over SSE (03 §22): `GET /api/v1/environments/:env_id/scratch_runs/:run_id/stream`
  with `accept: text/event-stream`, authenticated like `KetWeb.EventsTail` (a Bearer key or the `ket_session`
  cookie).

      retry: 2000

      id: 1
      event: log
      data: {"id":1,"event":"log","ts":1763632800124,"data":{"level":"info","message":"hi"}}

      : ping

  Authz and the events so far come from Op `scripts.scratch_stream` run with `subscribe: true`, then each new event
  is sent as it happens; the stream ends after `done`. `Last-Event-ID` (or `?after=`) resumes after that id (the
  run keeps its events 10 minutes). Every 15 s a ping, after re-running the Op: a run gone (or access lost) sends
  `event: error` (`{"code","message"}`) and ends.
  """
  import Plug.Conn

  alias Ket.{Error, Ops}
  alias KetWeb.{EventsTail, OpsRouter, Problem}

  @ping_ms 15_000
  @op "scripts.scratch_stream"

  @doc "Serves the stream of the run in `params` (`env_id`, `run_id`)."
  @spec call(Plug.Conn.t(), map(), String.t() | nil) :: Plug.Conn.t()
  def call(conn, params, request_id) do
    conn = fetch_query_params(conn)

    after_id =
      conn |> get_req_header("last-event-id") |> List.first() || conn.query_params["after"]

    input = Map.put(params, "after", after_id || 0)

    with {:ok, actor} <- EventsTail.actor(conn, request_id, params["env_id"]),
         {:ok, page} <-
           Ops.run(@op, actor, input, [subscribe: true] ++ OpsRouter.audit_opts(conn)) do
      conn
      |> put_resp_content_type("text/event-stream")
      |> put_resp_header("cache-control", "no-cache")
      |> send_chunked(200)
      |> start(page, %{actor: actor, input: input})
    else
      {:error, %Error{} = e} -> Problem.send(conn, e)
    end
  end

  defp start(conn, page, st) do
    ping()

    conn =
      case {chunk(conn, ["retry: 2000\n\n" | Enum.map(page.events, &frame/1)]), page.done} do
        {{:ok, conn}, false} -> loop(conn, Map.merge(st, %{run: page.run_id, last: page.next}))
        {{:ok, conn}, true} -> conn
        {{:error, _}, _} -> conn
      end

    drain()
    conn
  end

  defp loop(conn, st) do
    receive do
      {:ket_scratch_event, run, ev} when run == st.run ->
        on_event(conn, st, ev)

      :ket_scratch_ping ->
        ping()
        on_ping(conn, st)

      # Bandit's own messages stay for Bandit's selective receives (as KetWeb.EventsTail)
      other
      when not (is_tuple(other) and tuple_size(other) == 2 and
                    elem(other, 0) in [:bandit, :plug_conn]) ->
        loop(conn, st)
    end
  end

  defp on_event(conn, st, ev) do
    case {chunk(conn, frame(ev)), ev.event} do
      {{:ok, conn}, "done"} -> conn
      {{:ok, conn}, _} -> loop(conn, %{st | last: ev.id})
      {{:error, _}, _} -> conn
    end
  end

  defp on_ping(conn, st) do
    input = Map.merge(st.input, %{"after" => st.last, "limit" => 1})

    case Ops.run(@op, st.actor, input, OpsRouter.audit_opts(conn)) do
      {:ok, _} ->
        case chunk(conn, ": ping\n\n") do
          {:ok, conn} -> loop(conn, st)
          {:error, _} -> conn
        end

      {:error, e} ->
        err = Jason.encode!(%{code: e.code, message: e.message})

        case chunk(conn, ["event: error\ndata: ", err, "\n\n"]) do
          {:ok, conn} -> conn
          {:error, _} -> conn
        end
    end
  end

  defp frame(ev),
    do: [
      "id: ",
      Integer.to_string(ev.id),
      "\nevent: ",
      ev.event,
      "\ndata: ",
      Jason.encode!(ev),
      "\n\n"
    ]

  defp ping,
    do: Process.put(:ket_scratch_ping, Process.send_after(self(), :ket_scratch_ping, @ping_ms))

  # keep-alive: the next request on this process must not see this stream's timer or events
  defp drain do
    if ref = Process.delete(:ket_scratch_ping), do: Process.cancel_timer(ref)
    flush()
  end

  defp flush do
    receive do
      {:ket_scratch_event, _, _} -> flush()
      :ket_scratch_ping -> flush()
    after
      0 -> :ok
    end
  end
end
