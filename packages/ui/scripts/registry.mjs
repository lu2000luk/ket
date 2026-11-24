// Builds the shadcn registry item of the consent banner (06 §5.3.5) from registry/consent-banner.tsx into
// registry/consent-banner.json and server/priv/static/r/consent-banner.json, which every Ket install serves at
// /r/consent-banner.json (no docs site, R-4). `--check` fails when either committed copy is stale.
import { readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const out = [
  join(root, "registry/consent-banner.json"),
  join(root, "../../server/priv/static/r/consent-banner.json"),
];

export function item() {
  const content = readFileSync(join(root, "registry/consent-banner.tsx"), "utf8").replace(
    /\r\n/g,
    "\n",
  );
  const json = {
    $schema: "https://ui.shadcn.com/schema/registry-item.json",
    name: "consent-banner",
    type: "registry:component",
    title: "Ket consent banner",
    description:
      "Cookie consent banner for Ket (@ket/js ket.consent): Accept all and Reject all with the same weight, a granular settings layer, nothing pre-ticked, a persistent Privacy settings button.",
    dependencies: ["@ket/js"],
    files: [{ path: "components/ket/consent-banner.tsx", type: "registry:component", content }],
  };
  return `${JSON.stringify(json, null, 2)}\n`;
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const want = item();
  if (process.argv.includes("--check")) {
    const stale = out.filter((f) => {
      try {
        return readFileSync(f, "utf8") !== want;
      } catch {
        return true;
      }
    });
    if (stale.length) {
      console.error(`stale registry item: ${stale.join(", ")}; run pnpm --filter @ket/ui registry`);
      process.exit(1);
    }
  } else for (const f of out) writeFileSync(f, want);
}
