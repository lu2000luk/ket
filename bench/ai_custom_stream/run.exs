# AI24 / AI25 / spike S-AI-3 load client (04 §19): N concurrent `custom` provider streams against a running Ket,
# through the conversion script mock_convert.js and bench/mock-provider. Never run in CI or during development (the
# owner runs it on the reference node at the end of the milestone).
#
#   elixir bench/ai_custom_stream/run.exs --url http://ket:8080 --key ket_sk_... --streams 250 \
#     [--model "mockc/m;chunks=100;chunk_ms=100"] [--seconds 600] [--ramp 50]
#
# Per stream: TTFB (headers), first data chunk (AI24: compare with a direct run against the mock), inter-chunk gaps
# on arrival, completion and errors; prints p50/p99 per metric and how many streams finished. The convertStream
# p99 and watchdog kills come from Ket's telemetry (`[:ket, :scripts, :invoke]`, `/metrics`) read during the run;
# the batch window is the provider's `settings.stream_batch_ms` (S-AI-3: 10, 25 and 100 ms at 50, 100 and 250
# streams per workerd process).
Mix.install([{:mint, "1.11.0"}])

defmodule AICustomStream do
  def main(argv) do
    {o, _, _} =
      OptionParser.parse(argv,
        strict: [
          url: :string,
          key: :string,
          streams: :integer,
          model: :string,
          seconds: :integer,
          ramp: :integer
        ]
      )

    uri = URI.parse(Keyword.get(o, :url, "http://127.0.0.1:8080"))
    key = Keyword.fetch!(o, :key)
    n = Keyword.get(o, :streams, 250)
    model = Keyword.get(o, :model, "mockc/m;chunks=100;chunk_ms=100")
    deadline = System.monotonic_time(:millisecond) + Keyword.get(o, :seconds, 600) * 1000
    ramp = max(Keyword.get(o, :ramp, 50), 1)

    body =
      JSON.encode!(%{model: model, stream: true, messages: [%{role: "user", content: "hi"}]})

    1..n
    |> Task.async_stream(
      fn i ->
        # ramp: `ramp` new streams per second
        Process.sleep(div(i * 1000, ramp))
        loop(uri, key, body, deadline, [])
      end,
      max_concurrency: n,
      timeout: :infinity
    )
    |> Enum.flat_map(fn {:ok, rs} -> rs end)
    |> report()
  end

  defp loop(uri, key, body, deadline, acc) do
    if System.monotonic_time(:millisecond) > deadline,
      do: acc,
      else: loop(uri, key, body, deadline, [one(uri, key, body) | acc])
  end

  defp one(uri, key, body) do
    t0 = System.monotonic_time(:microsecond)
    scheme = if uri.scheme == "https", do: :https, else: :http
    {:ok, conn} = Mint.HTTP.connect(scheme, uri.host, uri.port, mode: :passive)
    headers = [{"content-type", "application/json"}, {"authorization", "Bearer " <> key}]
    {:ok, conn, ref} = Mint.HTTP.request(conn, "POST", "/ai/v1/chat/completions", headers, body)
    s = %{t0: t0, ttfb: nil, first: nil, last: nil, gaps: [], status: nil, done: false}
    r = recv(conn, ref, s)
    Mint.HTTP.close(conn)
    r
  rescue
    e -> %{error: Exception.message(e)}
  end

  defp recv(conn, ref, s) do
    case Mint.HTTP.recv(conn, 0, 60_000) do
      {:ok, conn, responses} ->
        now = System.monotonic_time(:microsecond)

        s =
          Enum.reduce(responses, s, fn
            {:status, ^ref, st}, s -> %{s | status: st}
            {:headers, ^ref, _}, s -> %{s | ttfb: now - s.t0}
            {:data, ^ref, _}, %{first: nil} = s -> %{s | first: now - s.t0, last: now}
            {:data, ^ref, _}, s -> %{s | gaps: [now - s.last | s.gaps], last: now}
            {:done, ^ref}, s -> %{s | done: true}
            _, s -> s
          end)

        if s.done, do: s, else: recv(conn, ref, s)

      {:error, _conn, e, _} ->
        Map.put(s, :error, inspect(e))
    end
  end

  defp report(rs) do
    ok = Enum.filter(rs, &(&1[:done] && &1[:status] == 200))
    IO.puts("streams: #{length(rs)}, finished ok: #{length(ok)}, errors: #{length(rs) - length(ok)}")

    for {name, vals} <- [
          ttfb_ms: Enum.map(ok, & &1.ttfb),
          first_chunk_ms: Enum.map(ok, & &1.first),
          gap_ms: Enum.flat_map(ok, & &1.gaps)
        ] do
      sorted = Enum.sort(vals)
      IO.puts("#{name}: p50 #{pct(sorted, 0.5)} p99 #{pct(sorted, 0.99)}")
    end
  end

  defp pct([], _), do: "n/a"

  defp pct(sorted, q) do
    i = min(round(q * length(sorted)), length(sorted) - 1)
    Float.round(Enum.at(sorted, i) / 1000, 3)
  end
end

AICustomStream.main(System.argv())
