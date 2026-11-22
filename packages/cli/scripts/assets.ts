// Copies what the local runtime needs into assets/ for the published package (03 §15.2: the same host build,
// capnp template and vendored script runtime the server embeds). In the workspace the CLI reads them in place.
import { copyFileSync, mkdirSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { ASSETS } from "../src/local/assets.ts";

const out = fileURLToPath(new URL("../assets/", import.meta.url));
mkdirSync(out, { recursive: true });
for (const [name, repoPath] of Object.entries(ASSETS)) copyFileSync(repoPath, out + name);
