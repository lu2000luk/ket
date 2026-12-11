// `buildEnd` of every static-host target (30 §5.1 step 4, §12.1): shapes `build/` for the host.

import { join } from "node:path";
import { publishLayout, TARGETS, type Target } from "./layout.ts";
import { writeNetlify } from "./netlify.ts";
import { writePages } from "./pages.ts";
import { writeVercel } from "./vercel.ts";

export async function adapt(target: string, opts: { app: string; base: string }) {
  const { app, base } = opts;
  if (!(TARGETS as readonly string[]).includes(target))
    throw new Error(`DOCS_TARGET must be docker, ${TARGETS.join(", ")}; got ${target}`);
  const t = target as Exclude<Target, "docker">;
  if (t === "static") publishLayout(join(app, "build", "client"), base, app);
  else if (t === "cloudflare") writePages(app, base);
  else if (t === "netlify") writeNetlify(app, base);
  else await writeVercel(app, base);
  console.log(`adapters: ${t} output ready`);
}
