defmodule KetWeb.PlaygroundStream do
  @moduledoc """
  A playground run live over SSE (04 §15.2, as built Milestone F):
  `GET /api/v1/environments/:env_id/ai/playground/runs/:run_id/stream` with `accept: text/event-stream`,
  authenticated like `KetWeb.EventsTail` (a Bearer key or the `ket_session` cookie) and authorized by Op
  `ai_playground.stream` (which subscribes this process to the run's PubSub topic).

      retry: 2000

      event: ready
      data: {"run_id":"9f2c41d07a3b55e1"}

      event: delta
      data: {"index":0,"text":"Hel"}

      event: result
      data: {"index":0,"model":"oai/gpt-5-mini","ok":true,...}

      event: done
      data: {"run_id":"9f2c41d07a3b55e1"}

  The caller opens the stream first and starts the run (`ai_playground.run` with the same `run_id` and
  `stream: true`) after `ready`, so no event is missed. The stream ends after `done`, or after 6 minutes (longer
  than the longest run); a ping comment every 15 s keeps proxies from cutting it.
  """
  import Plug.Conn

  alias Ket.AI.Playground
  alias Ket.{Error, Ops}
  alias KetWeb.{EventsTail, OpsRouter, Problem}

  @ping_ms 15_000
  @max_ms 360_000

  @doc "Serves the stream of the run in `params` (`env_id`, `run_id`)."
  @spec call(Plug.Conn.t(), map(), String.t() | nil) :: Plug.Conn.t()
  def call(conn, params, request_id) do
    opts = [subscribe: true] ++ OpsRouter.audit_opts(conn)

    with {:ok, actor} <- EventsTail.actor(conn, request_id, params["env_id"]),
         {:ok, %{run_id: run}} <-
           Ops.run("ai_playground.stream", actor, params, opts) do
      conn =
        conn
        |> put_resp_content_type("text/event-stream")
        |> put_resp_header("cache-control", "no-cache")
        # nginx and the like must not hold the events back
        |> put_resp_header("x-accel-buffering", "no")
        |> send_chunked(200)

      deadline = System.monotonic_time(:millisecond) + @max_ms

      conn =
        case chunk(conn, ["retry: 2000\n\n", frame("ready", %{run_id: run})]) do
          {:ok, conn} -> loop(conn, run, deadline)
          {:error, _} -> conn
        end

      done(Playground.topic(params["env_id"], run), run)
      conn
    else
      {:error, %Error{} = e} -> Problem.send(conn, e)
    end
  end

  defp loop(conn, run, deadline) do
    left = deadline - System.monotonic_time(:millisecond)

    receive do
      {:ai_playground_delta, ^run, i, text} ->
        send_on(conn, run, deadline, frame("delta", %{index: i, text: text}))

      {:ai_playground, ^run, result} ->
        send_on(conn, run, deadline, frame("result", result))

      {:ai_playground_done, ^run} ->
        _ = chunk(conn, frame("done", %{run_id: run}))
        conn
    after
      min(@ping_ms, max(left, 0)) ->
        if left <= 0, do: conn, else: send_on(conn, run, deadline, ": ping\n\n")
    end
  end

  defp send_on(conn, run, deadline, data) do
    case chunk(conn, data) do
      {:ok, conn} -> loop(conn, run, deadline)
      {:error, _} -> conn
    end
  end

  defp frame(event, data), do: ["event: ", event, "\ndata: ", Jason.encode!(data), "\n\n"]

  # keep-alive: the next request on this process must not see this run's messages
  defp done(topic, run) do
    Phoenix.PubSub.unsubscribe(Ket.PubSub, topic)
    flush(run)
  end

  defp flush(run) do
    receive do
      {:ai_playground_delta, ^run, _, _} -> flush(run)
      {:ai_playground, ^run, _} -> flush(run)
      {:ai_playground_done, ^run} -> flush(run)
    after
      0 -> :ok
    end
  end
end
