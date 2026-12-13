// Renders the single-node compose file with `docker compose config` (no containers, no images) and asserts the docs
// profile (30 §12.3, roadmap #608): without it no ket-docs service; with it the read-only ket-docs service, no
// published port, and Ket's KET_DOCS_UPSTREAM from .env. Run from anywhere: `node deploy/compose/check.mjs`.
import { execFileSync } from "node:child_process";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const fail = [];
const check = (name, ok, msg) => ok || fail.push(`${name}: ${msg}`);

function render(args, env = {}) {
  const out = execFileSync(
    "docker",
    ["compose", "-f", join(here, "docker-compose.yml"), ...args, "config", "--format", "json"],
    {
      cwd: here,
      encoding: "utf8",
      env: {
        ...process.env,
        COMPOSE_PROFILES: "",
        KET_DOCS_UPSTREAM: "",
        KET_SECRET_KEY_BASE: "x".repeat(64),
        KET_CH_PASSWORD: "x",
        ...env,
      },
    },
  );
  return JSON.parse(out).services;
}

const plain = render([]);
check("default", !plain["ket-docs"], "ket-docs runs without the docs profile");
check("default", !plain.ket.environment.KET_DOCS_UPSTREAM, "KET_DOCS_UPSTREAM set without docs");

for (const [name, args, env] of [
  ["--profile docs", ["--profile", "docs"], { KET_DOCS_UPSTREAM: "http://ket-docs:3000" }],
  ["COMPOSE_PROFILES", [], { COMPOSE_PROFILES: "docs", KET_DOCS_UPSTREAM: "http://ket-docs:3000" }],
]) {
  const s = render(args, env);
  const d = s["ket-docs"];
  check(name, d, "no ket-docs service");
  if (!d) continue;
  check(
    name,
    d.build?.dockerfile === "deploy/docker/docs.Dockerfile",
    "not built from docs.Dockerfile",
  );
  check(name, d.read_only === true, "root filesystem not read-only");
  check(name, (d.tmpfs ?? []).includes("/tmp"), "no tmpfs /tmp");
  check(name, !d.ports?.length, "ket-docs publishes a port");
  check(name, d.restart === "unless-stopped", "restart policy");
  check(name, d.environment.DOCS_PUBLIC_URL === "http://localhost:8080", "DOCS_PUBLIC_URL");
  check(name, d.environment.DOCS_PUBLIC === "false", "DOCS_PUBLIC default");
  check(
    name,
    s.ket.environment.KET_DOCS_UPSTREAM === "http://ket-docs:3000",
    "Ket has no KET_DOCS_UPSTREAM",
  );
}

if (fail.length) {
  console.error(fail.join("\n"));
  process.exit(1);
}
console.log("compose ok (default, docs profile)");
