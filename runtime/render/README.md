Server render worker (roadmap #286, plan 15 §6.3). `src/worker.ts` is bundled by `pnpm --filter @ket/render build` into the committed `server/priv/runtime/render/render.js` (with `@ket/chart-render` and the ECharts modules it uses); `Ket.Exports.Render` serves it under a `ket-render:<sha>` key and invokes it on the sandbox workerd pool with no bridge context (a test fails when `render.js` is stale).

Input (`call.input`): `{source: "insight" | "sql", result, viz?, want?: ["table", "svg"], theme?: "light" | "dark" | {background, accent, contrast}, width?, height?, locale?, timezone?, segment?}`. Output: `{result: {table?: {columns, rows}, svg?: string | null}}`, or `{error: {name, message}}` when the input is rejected.

PNG (`@resvg/resvg-wasm`) and PDF (`pdf-lib` + `@pdf-lib/fontkit`, Inter, `KET_RENDER_FONTS_DIR`) plug in after the SVG step once those dependencies are in the lockfile.

Tests: `pnpm --filter @ket/render test` (Node, no workerd); the workerd round trip is `server/test/ket/exports/render_e2e_test.exs`.
