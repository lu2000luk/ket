Server render worker (roadmap #286, plan 15 §6.3). `src/worker.ts` is bundled by `pnpm --filter @ket/render build` into the committed `server/priv/runtime/render/render.js` (with `@ket/chart-render` and the ECharts modules it uses); `Ket.Exports.Render` serves it under a `ket-render:<sha>` key and invokes it on the sandbox workerd pool with no bridge context (a test fails when `render.js` is stale).

Input (`call.input`): `{source: "insight" | "sql", result, viz?, want?: ["table", "svg"], theme?: "light" | "dark" | {background, accent, contrast}, width?, height?, locale?, timezone?, segment?}`. Output: `{result: {table?: {columns, rows}, svg?: string | null}}`, or `{error: {name, message}}` when the input is rejected.

PNG (`@resvg/resvg-wasm`) and PDF (`pdf-lib` + `@pdf-lib/fontkit`, Inter, `KET_RENDER_FONTS_DIR`) plug in after the SVG step once those dependencies are in the lockfile.

`src/legal-worker.ts` is a second bundle, `legal.js` (`Ket.Scripts.Render.legal/2`, plan 22 §14.5): the blocks of a legal document to a deterministic PDF and its field boxes. `src/legal.ts` lays the document out, `src/pdf.ts` writes the file (uncompressed, no dates) and `src/ttf.ts` embeds subsets of the Inter fonts in `fonts/` (OFL, v4.1 static TTF, `OFL.txt`); fallback fonts arrive in the input. No dependencies. `src/page.ts` runs in the dashboard, not in the worker: the page sizes of an uploaded PDF and one page of it alone, for the field placer.

Tests: `pnpm --filter @ket/render test` (Node, no workerd); the workerd round trip is `server/test/ket/exports/render_e2e_test.exs`.
