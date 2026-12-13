// Checks the Helm chart (08 §5.2, roadmap #126): `helm lint --strict` and `helm template` of three value sets, then
// asserts what the rendered manifests must hold. Run from deploy/helm with the pinned helm: `mise x -- node check.mjs`
// (or `just helm-check`). Needs helm on PATH; never talks to a cluster.
import { execFileSync } from "node:child_process";
import { dirname } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const base = [
  "--set",
  "clickhouse.url=http://ch:8123/ket",
  "--set",
  "appDb.url=postgres://ket:ket@pg/ket",
];
const helm = (args) => execFileSync("helm", args, { cwd: here, encoding: "utf8" });
const fail = [];
const check = (name, ok, msg) => ok || fail.push(`${name}: ${msg}`);

// one manifest per `---` document: its kind and name, and the raw text
const docs = (yaml) =>
  yaml
    .split(/^---$/m)
    .map((d) => ({
      kind: d.match(/^kind: (\S+)/m)?.[1],
      name: d.match(/^metadata:\n {2}name: (\S+)/m)?.[1],
      text: d,
    }))
    .filter((d) => d.kind);

const sets = {
  default: [],
  all: ["--set", "roles.all.enabled=true"],
  monitoring: [
    "--set",
    "monitoring.serviceMonitor=true",
    "--set",
    "roles.api.hpa.enabled=true",
    "--set",
    "roles.edge.hpa.enabled=true",
    "--set",
    "migrations.enabled=false",
    "--set",
    "cluster.enabled=false",
  ],
  // the docs site (30 §12.3, #608)
  docs: [
    "--set",
    "docs.enabled=true",
    "--set",
    "image.repository=ghcr.io/o/ket",
    "--set",
    "docs.features.feedback=true",
  ],
};

for (const [name, extra] of Object.entries(sets)) {
  helm(["lint", "--strict", "ket", ...base, ...extra]);
  const raw = helm(["template", "r", "ket", ...base, ...extra]);
  const out = docs(raw);
  const of = (kind) => out.filter((d) => d.kind === kind);
  const docsDeploy = of("Deployment").find((d) => d.name === "r-ket-docs");
  const workloads = [...of("Deployment"), ...of("StatefulSet")].filter((w) => w !== docsDeploy);

  for (const w of workloads) {
    check(name, /path: \/_health\/ready/.test(w.text), `${w.name} has no readiness probe`);
    check(
      name,
      /terminationGracePeriodSeconds: 60/.test(w.text),
      `${w.name} grace period is not 60 s`,
    );
    check(name, /name: KET_DRAIN_DELAY_MS/.test(w.text), `${w.name} has no drain delay`);
  }

  if (name === "default") {
    check(name, workloads.length === 4, `expected 4 workloads, got ${workloads.length}`);
    const edge = of("StatefulSet")[0];
    check(name, edge?.name === "r-ket-edge", "the edge role is not the StatefulSet");
    check(name, /volumeClaimTemplates/.test(edge?.text ?? ""), "edge has no WAL volume");
    check(name, /value: "edge,state"/.test(edge?.text ?? ""), "edge roles");
    check(
      name,
      of("Job").length === 1 && /args: \["schema", "up"\]/.test(of("Job")[0].text),
      "no migrate Job",
    );
    check(
      name,
      /helm.sh\/hook: pre-install,pre-upgrade/.test(of("Job")[0]?.text ?? ""),
      "migrate Job is not a hook",
    );
    check(
      name,
      !/template:[\s\S]*app.kubernetes.io\/name/.test(of("Job")[0]?.text ?? ""),
      "the headless Service selects the migrate Job pod",
    );
    check(
      name,
      workloads.every((w) => /KET_AUTO_MIGRATE\n\s+value: "false"/.test(w.text)),
      "pods migrate",
    );
    check(
      name,
      workloads.every((w) => /value: k8s_dns/.test(w.text)),
      "no k8s_dns cluster strategy",
    );
    const ing = of("Ingress")[0]?.text ?? "";
    check(name, /path: \/i\/[\s\S]*name: r-ket-edge/.test(ing), "/i/ does not route to the edge");
    check(
      name,
      /path: \/\n\s+pathType: Prefix\n\s+backend: \{ service: \{ name: r-ket-http/.test(ing),
      "/ does not route to the api",
    );
    check(name, of("NetworkPolicy").length === 1, "no NetworkPolicy");
    check(name, of("PodDisruptionBudget").length === 3, "PDBs for edge, api, scripts");
  }

  if (name === "all") {
    check(
      name,
      workloads.length === 1 && workloads[0].kind === "StatefulSet",
      "all = one StatefulSet",
    );
    check(name, /name: KET_ROLES\n\s+value: all/.test(workloads[0]?.text ?? ""), "KET_ROLES=all");
  }

  if (name === "monitoring") {
    check(name, of("ServiceMonitor").length === 1, "no ServiceMonitor");
    check(name, of("HorizontalPodAutoscaler").length === 1, "one HPA (api; never edge)");
    check(
      name,
      !/replicas:/.test(of("Deployment").find((d) => d.name === "r-ket-api")?.text ?? ""),
      "HPA and replicas both set",
    );
    check(name, of("Job").length === 0, "migrations off still renders the Job");
    check(
      name,
      workloads.every((w) => /KET_AUTO_MIGRATE\n\s+value: "true"/.test(w.text)),
      "pods do not migrate",
    );
    check(
      name,
      workloads.every((w) => !/RELEASE_DISTRIBUTION/.test(w.text)),
      "cluster off still distributes",
    );
  }

  if (name !== "docs")
    check(name, !docsDeploy && !/KET_DOCS_UPSTREAM/.test(raw), "docs on by default");

  if (name === "docs") {
    const d = docsDeploy?.text ?? "";
    check(name, docsDeploy, "no r-ket-docs Deployment");
    check(name, /image: ghcr.io\/o\/ket-docs:/.test(d), "docs image is not <repository>-docs");
    check(name, /readOnlyRootFilesystem: true/.test(d), "docs root filesystem not read-only");
    check(name, /runAsNonRoot: true/.test(d), "docs runs as root");
    check(name, /path: \/docs\/_health/.test(d), "no docs health probe");
    check(name, /name: DOCS_FEATURE_FEEDBACK\n\s+value: "on"/.test(d), "feature switch env");
    check(
      name,
      /name: DOCS_PUBLIC_URL\n\s+value: "https:\/\/ket.example.com"/.test(d),
      "DOCS_PUBLIC_URL",
    );
    check(
      name,
      !/app.kubernetes.io\/name: ket\n/.test(d.split("template:")[1] ?? ""),
      "Ket selectors match the docs pods",
    );
    check(
      name,
      of("Service").some((s) => s.name === "r-ket-docs" && /port: 3000/.test(s.text)),
      "no docs Service",
    );
    check(
      name,
      workloads.every((w) =>
        /name: KET_DOCS_UPSTREAM\n\s+value: http:\/\/r-ket-docs:3000/.test(w.text),
      ),
      "Ket pods have no KET_DOCS_UPSTREAM",
    );
    const ing = of("Ingress")[0]?.text ?? "";
    check(
      name,
      /path: \/docs\n\s+pathType: Prefix\n\s+backend: \{ service: \{ name: r-ket-docs/.test(ing) &&
        ing.indexOf("path: /docs") < ing.indexOf("path: /\n"),
      "/docs does not route to the docs Service before /",
    );
  }
}

// a required value missing fails the render
let refused = false;
try {
  execFileSync("helm", ["template", "r", "ket"], { cwd: here, stdio: "pipe" });
} catch {
  refused = true;
}
check("required", refused, "rendering without clickhouse.url should fail");

if (fail.length) {
  console.error(fail.join("\n"));
  process.exit(1);
}
console.log(`helm chart ok (${Object.keys(sets).join(", ")})`);
