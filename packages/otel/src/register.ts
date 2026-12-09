// `node --import @ket/otel/register app.js` (or `import "@ket/otel/register"` first): `initTracing()` from
// `KET_SECRET_KEY` and `KET_HOST`, flushed before exit and on SIGTERM.
import { initTracing } from "./index.ts";

const shutdown = await initTracing();
process.once("beforeExit", () => void shutdown());
process.once("SIGTERM", () => {
  void shutdown().finally(() => process.kill(process.pid, "SIGTERM"));
});
