Chart and table shaping without a DOM (roadmap #286, plan 15 §6.3). `apps/web` imports it through tsconfig paths, `runtime/render` bundles it into the server's render worker.

- `table(result)` / `sqlTable(result, viz)`: typed columns (`time` epoch seconds, `number`, `ratio` 0..1, `pct` 0..100, `duration` seconds, `text`) and raw rows: the dashboard's "View as table", CSV, XLSX and PDF tables. `toLong` gives `shape: long`; `formatCell` formats a cell for display.
- `insightOption(result, viz, theme)` / `sqlOption(result, viz, theme)`: one ECharts option per kind and viz, on the builders of `options.ts` (also used by the dashboard's ECharts charts).
- `chartTheme(triple)`: chart colours from a theme triple through `derive` (`theme.ts`, the dashboard's theme derivation).
- `data.ts` (columns, LTTB downsampling), `sql.ts` (the SQL viz model), `format.ts`, `types.ts` (insight results).

Tests: `pnpm --filter @ket/chart-render test`.
