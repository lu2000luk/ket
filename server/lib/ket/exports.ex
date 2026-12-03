defmodule Ket.Exports do
  @moduledoc """
  File export of insights, dashboards and report runs (15 §6): the encoders of the export engine (#286).
  `Ket.Exports.Csv` (RFC 4180 with formula defusing) and `Ket.Exports.Xlsx` (in-house over `:zip`) write the tables
  the shared shaper gives; `Ket.Scripts.Render` runs the render worker (`runtime/render`: the shaper and ECharts SSR
  SVG) on the sandbox workerd pool. The Ops (`insights.export`, `dashboards.export`, `reports.export`) build on
  these. No dependencies, so any context can encode (`Ket.Insights.SQL` downloads use the CSV encoder).
  """
  use Boundary, deps: [Ket.Error], exports: [Csv, Grid, Xlsx]
end
