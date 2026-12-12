// Build step 1 (30 §5.1, §11.1): prints the versions a build of this checkout would emit (app/content/versions-git.ts
// resolves them; scripts/data.mjs builds them). Env: DOCS_VERSIONS (all-current-major; latest, all, next, checkout,
// x.y; comma-separated), DOCS_NEXT_REF (master), DOCS_VERSION (the label of a checkout-only build), DOCS_REPO_ROOT.
//   node scripts/versions.mjs
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { resolveVersions } from "../app/content/versions-git.ts";

const repo = resolve(
  process.env.DOCS_REPO_ROOT || fileURLToPath(new URL("../../..", import.meta.url)),
);
const { versions, note } = resolveVersions(repo);
if (note) console.log(`docs versions: ${note}`);
console.log(JSON.stringify(versions, null, 2));
