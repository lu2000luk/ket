defmodule Ket.Insights.Paths do
  @moduledoc """
  Shapes paths rows (`Ket.Query.Paths`) into the response:

      %{kind: "paths", timezone: "UTC", types: ["event", "page", "screen"], steps: 5, edge_limit: 50,
        start: nil | %{type: "page", name: "/"}, end: nil | %{type: "event", name: "buy"},
        nodes: [%{level: 1, node: %{type: "page", name: "/"}, count: 10}],
        edges: [%{level: 1, source: %{type: "page", name: "/"}, target: %{type: "event", name: "buy"}, count: 4}],
        meta: %{query_ms, rows_read, bytes_read, plans: [:raw], rollup: nil, sampled, cached: false}}

  Counts are sessions (users with `per: "user"` or around a funnel). A node is at step `level` of the path;
  an edge at `level` goes from step `level` to `level + 1`. Per level, nodes and edges past `edge_limit` are
  summed into `%{type: "other", name: "$other"}`. Per node, `drop_off` counts the paths that end there and
  `continued` the rest. The response also echoes `per`, `window`, `funnel_step` and `funnel_mode`.
  """

  @types %{"e:" => "event", "p:" => "page", "s:" => "screen"}

  def shape(ast, prep, [{_cur, res}]) do
    o = ast.paths
    {nodes, edges} = Enum.split_with(res.rows, fn [k | _] -> k == 0 end)

    %{
      kind: "paths",
      timezone: prep.timezone,
      types: o.types,
      steps: o.steps,
      edge_limit: o.edge_limit,
      start: o.start,
      end: o.end,
      per: o.per,
      window: o.window,
      funnel_step: o.funnel_step,
      funnel_mode: if(o.funnel_step, do: o.funnel_mode),
      nodes:
        for [_, l, s, _, c, dc] <- nodes do
          {c, dc} = {scale(c, ast.sampling), scale(dc, ast.sampling)}
          %{level: l, node: to_node(s), count: c, drop_off: dc, continued: c - dc}
        end,
      edges:
        for(
          [_, l, s, d, c, _] <- edges,
          do: %{level: l, source: to_node(s), target: to_node(d), count: scale(c, ast.sampling)}
        ),
      meta:
        Map.merge(res.meta, %{plans: [:raw], rollup: nil, sampled: ast.sampling, cached: false})
    }
  end

  defp to_node("$other"), do: %{type: "other", name: "$other"}
  defp to_node(<<p::binary-size(2), name::binary>>), do: %{type: @types[p], name: name}

  defp scale(c, nil), do: c
  defp scale(c, f), do: round(c / f)
end
