defmodule KetWeb.Obs.LokiTail do
  @moduledoc """
  `GET /obs/v1/loki/loki/api/v1/tail` (21 §5.3.3): Loki's live tail over a WebSocket. Every second the socket runs
  the log query forward (Op `obs.logql`) from the last line it sent to now minus `delay_for`, and sends the new
  lines as `{"streams": [{"stream", "values"}], "dropped_entries": null}` text frames. A query error is sent as
  `{"error": message}` and closes the socket (1011); a tail lasts at most an hour.
  """
  @behaviour WebSock

  @poll_ms 1_000
  @max_ms 3_600_000

  @doc "Upgrades the request; `st` holds the actor, env, query, limit, delay, start and the Op's options."
  def upgrade(conn, st) do
    WebSockAdapter.upgrade(conn, __MODULE__, st, timeout: 120_000, max_frame_size: 65_536)
  rescue
    e in WebSockAdapter.UpgradeError ->
      KetWeb.Obs.text_error(conn, Ket.Error.new(:invalid_input, Exception.message(e)))
  end

  @impl true
  def init(st) do
    send(self(), :ket_tail_poll)
    Process.send_after(self(), :ket_tail_end, @max_ms)
    {:ok, Map.merge(st, %{cursor_ms: st.start_ms, seen: MapSet.new()})}
  end

  @impl true
  def handle_in(_frame, st), do: {:ok, st}

  @impl true
  def handle_info(:ket_tail_poll, st) do
    Process.send_after(self(), :ket_tail_poll, @poll_ms)

    case poll(st) do
      {:ok, [], st} ->
        {:ok, st}

      {:ok, streams, st} ->
        {:push, {:text, frame(streams)}, st}

      {:error, msg} ->
        {:stop, :normal, {1011, "query failed"}, [{:text, Jason.encode!(%{error: msg})}], st}
    end
  end

  def handle_info(:ket_tail_end, st), do: {:stop, :normal, 1000, st}
  def handle_info(_msg, st), do: {:ok, st}

  @doc false
  # one poll: the new lines since the cursor, and the advanced cursor
  def poll(st) do
    to = System.os_time(:millisecond) - st.delay_s * 1000

    input = %{
      "env_id" => st.env_id,
      "kind" => "query_range",
      "query" => st.query,
      "start" => iso(st.cursor_ms),
      "end" => iso(max(to, st.cursor_ms + 1)),
      "limit" => st.limit,
      "direction" => "forward"
    }

    opts = [ip: st.ip, user_agent: st.user_agent] ++ st.query_opts

    case Ket.Ops.run("obs.logql", st.actor, input, opts) do
      {:ok, %{result_type: "streams", streams: streams}} ->
        with {out, st} <- fresh(streams, st), do: {:ok, out, st}

      {:ok, _metric} ->
        {:error, "tail takes a log query"}

      {:error, e} ->
        {:error, e.message}
    end
  end

  # drops lines already sent (the cursor's millisecond is read again), moves the cursor to the newest line
  defp fresh(streams, st) do
    entries =
      for s <- streams,
          [ns, line] <- s.values,
          not MapSet.member?(st.seen, {ns, s.labels, line}),
          do: {String.to_integer(ns), s.labels, line}

    case entries do
      [] ->
        {[], st}

      _ ->
        last_ms = entries |> Enum.map(fn {ns, _, _} -> div(ns, 1_000_000) end) |> Enum.max()

        at_last =
          for {ns, l, line} <- entries,
              div(ns, 1_000_000) == last_ms,
              do: {Integer.to_string(ns), l, line}

        seen =
          if last_ms == st.cursor_ms,
            do: MapSet.union(st.seen, MapSet.new(at_last)),
            else: MapSet.new(at_last)

        {group(entries), %{st | cursor_ms: last_ms, seen: seen}}
    end
  end

  defp group(entries) do
    entries
    |> Enum.sort_by(fn {ns, _, _} -> ns end)
    |> Enum.group_by(fn {_, labels, _} -> labels end, fn {ns, _, line} ->
      [Integer.to_string(ns), line]
    end)
    |> Enum.map(fn {labels, values} -> %{stream: labels, values: values} end)
  end

  defp frame(streams), do: Jason.encode!(%{streams: streams, dropped_entries: nil})

  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
end
