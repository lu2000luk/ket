// Checks the KRM DaemonSet of the Helm chart (26 §11.3, roadmap #550): off by default, and with
// krm.daemonset.enabled a DaemonSet with host mounts, hostPID, every-taint tolerations, KRM_NAME from the node name
// and the enrollment key from a Secret, never selected by Ket's own services. Run from deploy/helm with the pinned
// helm: `mise x -- node check-krm.mjs`. Needs helm on PATH; never talks to a cluster.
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
const helm = (args, opts = {}) =>
  execFileSync("helm", args, { cwd: here, encoding: "utf8", ...opts });
const docs = (yaml) => yaml.split(/^---$/m).filter((d) => /^kind: /m.test(d));
const fail = [];
const check = (ok, msg) => ok || fail.push(msg);

check(
  !docs(helm(["template", "r", "ket", ...base])).some((d) => /^kind: DaemonSet/m.test(d)),
  "DaemonSet on by default",
);

const on = [
  ...base,
  "--set",
  "krm.daemonset.enabled=true",
  "--set",
  "krm.daemonset.enrollmentKeySecret=ket-krm-enroll",
  "--set",
  "image.repository=ghcr.io/o/ket",
];
helm(["lint", "--strict", "ket", ...on]);
const out = docs(helm(["template", "r", "ket", ...on]));
const ds = out.find((d) => /^kind: DaemonSet/m.test(d)) ?? "";
check(ds, "no DaemonSet with krm.daemonset.enabled");
check(/hostPID: true/.test(ds), "no hostPID");
check(/hostNetwork: true/.test(ds), "no hostNetwork");
check(/- operator: Exists/.test(ds), "no every-taint toleration");
check(/name: KRM_NAME\n\s+value: "\$\(NODE_NAME\)"/.test(ds), "KRM_NAME is not the node name");
check(/fieldPath: spec\.nodeName/.test(ds), "NODE_NAME is not from the downward API");
check(
  /name: KRM_TOKEN\n\s+valueFrom:\n\s+secretKeyRef:\n\s+name: ket-krm-enroll\n\s+key: key/.test(ds),
  "enrollment key Secret",
);
check(
  /name: KRM_ENDPOINT\n\s+value: "https:\/\/ket\.example\.com"/.test(ds),
  "endpoint defaults to publicUrl",
);
check(/name: KRM_HOST_ROOT\n\s+value: \/host/.test(ds), "no host root");
check(/mountPath: \/host, readOnly: true/.test(ds), "host / is not mounted read-only");
check(/path: \/var\/lib\/krm, type: DirectoryOrCreate/.test(ds), "no state hostPath");
check(/image: "ghcr\.io\/o\/ket-krm:/.test(ds), "the image is not <repository>-krm");
check(
  /app\.kubernetes\.io\/name: ket-krm/.test(ds),
  "pods share Ket's name label (cluster DNS would select them)",
);

let refused = false;
try {
  helm(["template", "r", "ket", ...base, "--set", "krm.daemonset.enabled=true"], { stdio: "pipe" });
} catch {
  refused = true;
}
check(refused, "enabled without an enrollment key Secret should fail");

if (fail.length) {
  console.error(fail.join("\n"));
  process.exit(1);
}
console.log("helm krm DaemonSet ok");
