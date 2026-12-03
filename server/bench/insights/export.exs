# UP17 (08 §2.12, 15 §6): server export render. Budgets: one insight chart ≤ 1.5 s, a one-page file ≤ 2 s, a
# 20-tile dashboard file ≤ 15 s on the reference runner [est.]. Harness only: never run by agents.
#
#   * `insight_chart`: one SQL bar chart through the render worker (`Ket.Scripts.Render`, sandbox workerd pool).
#     Skipped when the scripts runtime is not running (no workerd).
#   * `dashboard_svg_20`: the 20-tile grid image (`Ket.Exports.Grid.svg/2`) from fixture tables, plus 20 worker
#     charts when the runtime runs (what `dashboards.export` svg does after its queries).
#   * `dashboard_xlsx_20`: the 20-sheet workbook (`Ket.Exports.Xlsx.write/3`), 2 000 rows per tile.
#
# PNG and PDF land with the worker's image step (plan 15 §6.3 as built); add their jobs here then.
# Queries are not part of the budget (Q2–Q7 cover them). Writes medians and p99 (ns) to $KET_BENCH_OUT.
#
#   cd server && MIX_ENV=test mix run bench/insights/export.exs
#   Windows: MIX_ENV=test scripts/dmix run bench/insights/export.exs
alias Ket.Exports.{Grid, Xlsx}
alias Ket.Scripts.Render

out = System.get_env("KET_BENCH_OUT", "tmp/bench/export.json")

sql = %{
  columns: [%{name: "day", type: "Date"}, %{name: "n", type: "UInt64"}],
  rows: for(d <- 1..30, do: ["2026-03-#{String.pad_leading("#{d}", 2, "0")}", "#{d * 7}"]),
  sql: "",
  meta: %{}
}

viz = %{type: "bar", x: "day", y: ["n"]}
worker? = Ket.Scripts.Bridge.running?()

chart = fn {w, h} ->
  {:ok, %{"svg" => svg}} =
    Render.render(%{source: :sql, result: sql, viz: viz, want: [:svg], width: w, height: h})

  svg
end

tiles = for i <- 1..20, do: %{"id" => "t#{i}", "type" => "query", "w" => 6, "h" => 3}
placements = Grid.place(tiles)
cols = [%{"name" => "day", "type" => "text"}, %{"name" => "n", "type" => "number"}]
rows = for i <- 1..2_000, do: ["2026-03-01 #{rem(i, 24)}h", i]

dashboard_svg = fn ->
  blocks =
    for p <- placements do
      body = if worker?, do: {:svg, chart.(Grid.body_size(p, 1200))}, else: {:table, cols, rows}
      %{placement: p, title: p.tile["id"], body: body}
    end

  Grid.svg(blocks, title: "Bench", meta: "bench · 30d", theme: "light")
end

dashboard_xlsx = fn ->
  path = Path.join(System.tmp_dir!(), "ket-bench-#{System.unique_integer([:positive])}.xlsx")
  sheets = for p <- placements, do: {:table, p.tile["id"], cols, rows}
  {:ok, _} = Xlsx.write(path, sheets ++ [{:pairs, "Query", [{"Bench", true}]}])
  File.rm!(path)
end

jobs =
  %{"dashboard_svg_20" => dashboard_svg, "dashboard_xlsx_20" => dashboard_xlsx}
  |> then(&if(worker?, do: Map.put(&1, "insight_chart", fn -> chart.({960, 540}) end), else: &1))

unless worker?,
  do: IO.puts("scripts runtime not running: insight_chart skipped, tiles drawn as tables")

suite = Benchee.run(jobs, warmup: 2, time: 10, memory_time: 0, print: [fancy_config: false])

result =
  Map.new(suite.scenarios, fn s ->
    st = s.run_time_data.statistics
    {s.name, %{median_ns: st.median, p99_ns: st.percentiles[99]}}
  end)

File.mkdir_p!(Path.dirname(out))
File.write!(out, Jason.encode!(result, pretty: true))
IO.puts("wrote #{out}")
