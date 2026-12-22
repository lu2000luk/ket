// Nodes (#557): the config editor (sources, a duration edit, a lock, the patch and the lock saved, validation
// problems on their keys) and the add-node wizard (create, install commands with the token, connected) and its
// enrollment keys.
import { waitFor, within } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import { ApiError } from "@/lib/api/client";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

const BASE = "/acme/app/production";
const PERMS = [
  "monitors:read",
  "monitors:write",
  "monitors:admin",
  "analytics:read",
  "alerts:write",
];

const SCHEMA = {
  type: "object",
  $defs: {
    Duration: {
      anyOf: [
        { type: "integer", minimum: 0 },
        { type: "string", pattern: "^[0-9]+(ms|s|m|h|d)$" },
      ],
    },
    Lock: { anyOf: [{ enum: ["none", "all"] }, { type: "array", items: { type: "string" } }] },
  },
  properties: {
    flush_interval: {
      $ref: "#/$defs/Duration",
      default: "10s",
      description: "how often batches are sent",
    },
    max_series: { type: "integer", minimum: 1, default: 10000 },
    labels: { type: "object", additionalProperties: { type: "string" } },
    lock: { $ref: "#/$defs/Lock" },
    collectors: {
      type: "object",
      properties: {
        cpu: {
          type: "object",
          properties: {
            enabled: { type: "boolean", default: true },
            interval: { $ref: "#/$defs/Duration", default: "10s" },
          },
        },
      },
    },
  },
};

const MONITOR = {
  id: "krm_1",
  env_id: "env_production",
  name: "web-1",
  hostname: "web-1.internal",
  state: "online",
  enabled: true,
  os: "linux",
  arch: "amd64",
  agent_version: "1.4.0",
  labels: { role: "web" },
  profile_ids: ["krp_1"],
  lock: "none",
  config_version: 3,
  applied_version: 3,
  last_seen_at: new Date().toISOString(),
  created_at: "2026-12-01T09:00:00Z",
  collectors: { cpu: { state: "ok" } },
  inventory: { cpus: 8, mounts: ["/", "/data"] },
};

const CONFIG = {
  monitor_id: "krm_1",
  version: { id: "krv_3", version: 3, acked_at: "2026-12-09T10:00:00Z", ack_ok: true },
  applied_version: 3,
  lock: "none",
  config: {
    flush_interval: "10s",
    collectors: { cpu: { interval: "15s" } },
    labels: { role: "web" },
  },
  effective: {},
  sources: {
    flush_interval: "default",
    "collectors.cpu.interval": "profile:krp_1",
    "labels.role": "monitor",
  },
  local: { applied: [], ignored: [{ key: "transport.endpoint", reason: "locked" }] },
};

function api(extra: Record<string, (input: unknown) => unknown> = {}) {
  const o = org("acme", [project("app", [env("production", "production")], PERMS)]);
  return mockApi({
    requests: signedIn(me({ orgs: [o] })),
    ops: {
      "krm_monitors.status": () => MONITOR,
      "krm_monitors.get": () => MONITOR,
      "krm_monitors.list": () => ({ monitors: [], next: null }),
      "krm_monitors.update": (input) => ({ ...MONITOR, ...(input as object) }),
      "krm_config.get": () => CONFIG,
      "krm_config.schema": () => ({ schema: SCHEMA, defaults: {}, version: 1 }),
      "krm_config.update": () => CONFIG,
      "krm_profiles.list": () => ({
        profiles: [
          { id: "krp_1", name: "linux-web", config: {}, position: 0, monitor_ids: ["krm_1"] },
        ],
      }),
      "krm_metrics.catalog": () => ({ collectors: [], metrics: [], common_labels: [] }),
      "krm_enrollment.list": () => ({ keys: [] }),
      ...extra,
    },
  });
}

const callOf = (a: ReturnType<typeof api>, name: string) =>
  a.calls.filter((c) => c.name === name).at(-1)?.input;

describe("node config editor", () => {
  it("shows where values come from and the ignored krm.toml keys", async () => {
    const { findByRole, findByText, getByText, user } = renderRoute(`${BASE}/nodes/krm_1/config`, {
      api: api(),
    });
    expect(await findByText("Default")).toBeTruthy();
    expect(getByText("This node")).toBeTruthy();
    await user.click(await findByRole("button", { name: "CPU" }));
    expect(await findByText("Profile linux-web")).toBeTruthy();
    expect(getByText("transport.endpoint")).toBeTruthy();
    expect(getByText("v3 · Applied")).toBeTruthy();
  });

  it("saves a changed interval as a patch and a lock on the monitor", async () => {
    const a = api();
    const { findByLabelText, getByRole, getByLabelText, user } = renderRoute(
      `${BASE}/nodes/krm_1/config`,
      {
        api: a,
      },
    );
    const flush = await findByLabelText("Flush interval");
    await user.clear(flush);
    await user.type(flush, "30s");
    await user.click(getByRole("button", { name: "Lock flush_interval against krm.toml" }));
    await user.type(getByLabelText("What changed (optional)"), "slower flushes");
    await user.click(getByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(callOf(a, "krm_config.update")).toEqual({
        env_id: "env_production",
        monitor: "krm_1",
        patch: { flush_interval: "30s" },
        summary: "slower flushes",
      }),
    );
    expect(callOf(a, "krm_monitors.update")).toEqual({
      env_id: "env_production",
      monitor: "krm_1",
      lock: ["flush_interval"],
    });
  });

  it("flags a bad duration and puts the server's problems on their keys", async () => {
    const a = api({
      "krm_config.update": () => {
        throw new ApiError(422, "invalid_input", "invalid config", {
          errors: [{ path: "max_series", message: "must be at most 1000000" }],
        });
      },
    });
    const { findAllByText, findByLabelText, findByText, getByLabelText, getByRole, user } =
      renderRoute(`${BASE}/nodes/krm_1/config`, { api: a });
    const flush = await findByLabelText("Flush interval");
    await user.clear(flush);
    await user.type(flush, "soon");
    expect(await findByText("A number with ms, s, m, h or d, e.g. 10s")).toBeTruthy();
    await user.type(getByLabelText("Max series"), "99999999");
    await user.click(getByRole("button", { name: "Save" }));
    expect((await findAllByText(/must be at most 1000000/)).length).toBeGreaterThan(0);
    expect(callOf(a, "krm_config.update")).toEqual({
      env_id: "env_production",
      monitor: "krm_1",
      // the cleared interval falls back to the inherited value; the bad text never reaches the patch
      patch: { flush_interval: null, max_series: 99999999 },
    });
  });
});

describe("node runtimes", () => {
  it("shows what is measured and adds a target for a detected runtime", async () => {
    const targets = [{ name: "node", runtime: "java", match: { exe: "java" } }];
    const detected = (runtime: string, pid: number, exe: string) => ({
      monitor_id: "krm_1",
      runtime: { runtime, "process.pid": pid, exe, methods: [] },
    });
    const a = api({
      "krm_config.get": () => ({ ...CONFIG, config: { runtimes: targets } }),
      "krm_runtimes.detected": () => ({
        runtimes: [detected("java", 7, "/opt/jdk/bin/java"), detected("node", 9, "/usr/bin/node")],
        total: 812,
      }),
      "krm_metrics.runtimes": () => ({
        rows: [
          {
            monitor_id: "krm_1",
            key: { runtime: "java", target: "node", "process.pid": "7" },
            metrics: { "krm.runtime.up": 0, "krm.runtime.memory.heap": 1024 },
          },
        ],
      }),
    });
    const { findByText, findByRole, user } = renderRoute(`${BASE}/nodes/krm_1/runtimes`, {
      api: a,
    });
    expect(await findByText("Down")).toBeTruthy();
    expect(await findByText("Watched")).toBeTruthy();
    expect(await findByText("2 of 812 shown")).toBeTruthy();
    await user.click(await findByRole("button", { name: "Add watch" }));
    await waitFor(() =>
      expect(callOf(a, "krm_config.update")).toMatchObject({
        patch: {
          runtimes: [
            ...targets,
            { name: "node-2", runtime: "node", match: { exe: "/usr/bin/node" } },
          ],
        },
      }),
    );
  });
});

describe("add node wizard", () => {
  it("creates the node, shows the install commands with the token and turns connected", async () => {
    const a = api({
      "krm_monitors.create": (input) => ({
        ...MONITOR,
        state: "pending",
        name: (input as { name: string }).name,
      }),
      "krm_monitors.install_commands": () => ({
        commands: [
          {
            method: "service",
            os: "linux",
            arch: "amd64",
            command:
              "curl -fsSL https://ket.example/krm/install.sh | sh -s -- --token ket_krm_secret",
          },
          {
            method: "docker",
            os: "linux",
            arch: null,
            command: "docker run -e KRM_TOKEN=ket_krm_secret ket/krm",
          },
        ],
        token: "ket_krm_secret",
      }),
      "krm_monitors.get": () => ({ ...MONITOR, state: "online" }),
    });
    const { findAllByRole, findByRole, findByText, user } = renderRoute(`${BASE}/nodes`, {
      api: a,
    });
    await findByText("No nodes yet");
    await user.click((await findAllByRole("button", { name: "Add node" }))[0]);
    const dialog = await findByRole("dialog");
    await user.type(within(dialog).getByPlaceholderText("web-1"), "Web-2");
    await user.click(within(dialog).getByRole("button", { name: "Create" }));
    await waitFor(() =>
      expect(callOf(a, "krm_monitors.create")).toEqual({ env_id: "env_production", name: "web-2" }),
    );
    expect(await findByText(/install\.sh \| sh -s -- --token ket_krm_secret/)).toBeTruthy();
    expect(callOf(a, "krm_monitors.install_commands")).toEqual({
      env_id: "env_production",
      monitor: "krm_1",
      mint_token: true,
    });
    expect(await findByText("The token in these commands is shown once")).toBeTruthy();
    expect(await findByText("web-2 connected")).toBeTruthy();
    // minting rotates the token: the connected refetch must not mint (and replace the shown command) again
    expect(a.calls.filter((c) => c.name === "krm_monitors.install_commands")).toHaveLength(1);
  });

  it("refuses a name the agent cannot use", async () => {
    const a = api();
    const { findAllByRole, findByRole, findByText, user } = renderRoute(`${BASE}/nodes`, {
      api: a,
    });
    await findByText("No nodes yet");
    await user.click((await findAllByRole("button", { name: "Add node" }))[0]);
    const dialog = await findByRole("dialog");
    const name = within(dialog).getByPlaceholderText("web-1");
    await user.type(name, "-bad name");
    await user.click(within(dialog).getByRole("button", { name: "Create" }));
    expect(await findByText(/Use lowercase letters/)).toBeTruthy();
    expect(callOf(a, "krm_monitors.create")).toBeUndefined();
  });

  it("creates an enrollment key and shows it once", async () => {
    const a = api({
      "krm_enrollment.create": () => ({
        id: "key_1",
        name: "fleet",
        token: "ket_krm_enroll_secret",
      }),
    });
    const { findAllByRole, findByRole, findByText, user } = renderRoute(`${BASE}/nodes`, {
      api: a,
    });
    await findByText("No nodes yet");
    await user.click((await findAllByRole("button", { name: "Add node" }))[0]);
    const dialog = await findByRole("dialog");
    await user.click(within(dialog).getByRole("tab", { name: "Enrollment keys" }));
    await user.click(await within(dialog).findByRole("button", { name: "New key" }));
    await user.type(within(dialog).getByPlaceholderText("web fleet"), "fleet");
    await user.type(within(dialog).getByPlaceholderText("web-*"), "web-*");
    await user.click(within(dialog).getByRole("button", { name: "Create key" }));
    await waitFor(() =>
      expect(callOf(a, "krm_enrollment.create")).toEqual({
        env_id: "env_production",
        name: "fleet",
        name_pattern: "web-*",
      }),
    );
    expect(await findByText(/ket_krm_enroll_secret/)).toBeTruthy();
  });
});

// #572: Railway services as groups with their replicas (27 §15)
describe("Railway on the Nodes page", () => {
  const rw = (id: string, name: string, ref: Record<string, unknown>, extra = {}) => ({
    ...MONITOR,
    id,
    name,
    os: null,
    arch: null,
    agent_version: null,
    labels: {},
    platform: "railway",
    group_key: "railway:svc_ket",
    platform_ref: { service_id: "svc_ket", service: "ket", ...ref },
    ...extra,
  });
  const MONITORS = [
    MONITOR,
    rw("krm_s", "rw.ket", { kind: "service" }),
    rw(
      "krm_r1",
      "ket@7f3c2a1b",
      {
        kind: "replica",
        replica_id: "rep-1",
        region: "europe-west4-drams3a",
        status: "RUNNING",
        deployment_id: "9a8b7c6d5e4f",
      },
      { self: true },
    ),
    rw("krm_r2", "rw.ket.0f1e2d3c", {
      kind: "replica",
      replica_id: "rep-2",
      region: "us-west2",
      status: "INITIALIZING",
    }),
  ];
  const REPLICAS = {
    strategy: "railway",
    strategy_note: null,
    polled_at: Date.now(),
    next: null,
    items: [
      {
        node: "ket@10.250.0.4",
        address: "10.250.0.4",
        hostname: "7f3c2a1b",
        replica_id: "rep-1",
        region: "europe-west4-drams3a",
        deployment_id: "9a8b7c6d5e4f",
        roles: ["edge", "api", "query", "ai", "scripts", "jobs", "state"],
        state: "clustered",
        self: true,
        via: [],
        first_seen_at: null,
        error: null,
        monitor_id: "krm_r1",
        monitor_name: "ket@7f3c2a1b",
        railway_status: "RUNNING",
      },
      {
        node: null,
        address: null,
        hostname: null,
        replica_id: "rep-2",
        region: "us-west2",
        deployment_id: null,
        roles: [],
        state: "joining",
        self: false,
        via: ["railway"],
        first_seen_at: Date.now(),
        error: null,
        monitor_id: "krm_r2",
        monitor_name: "rw.ket.0f1e2d3c",
        railway_status: "INITIALIZING",
      },
    ],
  };

  it("groups a service's sum row and replicas with region, node, roles, cluster and Railway status", async () => {
    const a = api({
      "krm_monitors.list": () => ({ monitors: MONITORS, next: null }),
      "railway_replicas.list": () => REPLICAS,
    });
    const { findByText, getByText } = renderRoute(`${BASE}/nodes`, { api: a });
    expect(await findByText("2 replicas")).toBeTruthy();
    expect(getByText("Machines")).toBeTruthy();
    expect(getByText("Railway")).toBeTruthy();
    expect(await findByText("ket@10.250.0.4")).toBeTruthy();
    expect(getByText("Amsterdam")).toBeTruthy();
    expect(getByText("California")).toBeTruthy();
    expect(getByText("all")).toBeTruthy();
    expect(getByText("Clustered")).toBeTruthy();
    expect(getByText("Joining")).toBeTruthy();
    expect(getByText("Running")).toBeTruthy();
    expect(getByText("Initializing")).toBeTruthy();
    expect(callOf(a, "krm_monitors.list")).toMatchObject({ hide_retired: true });
    expect(callOf(a, "railway_replicas.list")).toMatchObject({ org_id: expect.any(String) });
  });

  it("lists retired replicas when the state filter asks for them", async () => {
    const a = api({
      "krm_monitors.list": () => ({
        monitors: [rw("krm_r3", "rw.ket.dead0001", { kind: "replica" }, { state: "retired" })],
        next: null,
      }),
      "railway_replicas.list": () => ({ ...REPLICAS, items: [] }),
    });
    const { findAllByText, findByText } = renderRoute(`${BASE}/nodes?state=retired`, { api: a });
    expect(await findByText("rw.ket.dead0001")).toBeTruthy();
    expect((await findAllByText("Retired")).length).toBeGreaterThan(0);
    expect(callOf(a, "krm_monitors.list")).toMatchObject({ state: "retired" });
  });

  it("does not ask for replicas without Railway rows", async () => {
    const a = api({ "krm_monitors.list": () => ({ monitors: [MONITOR], next: null }) });
    const { findByText, queryByText } = renderRoute(`${BASE}/nodes`, { api: a });
    expect(await findByText("web-1")).toBeTruthy();
    expect(queryByText("Machines")).toBeNull();
    expect(a.calls.some((c) => c.name === "railway_replicas.list")).toBe(false);
  });
});
