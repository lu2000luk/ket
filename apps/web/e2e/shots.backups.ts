// Screenshot fixtures of the backup screens (13 §11, #255): /admin/backups (plans, runs and the run drawer,
// restores, maintenance), the plan editor, the restore wizard's dry run report, the org page and the project page
// with its env column. Realistic mocked Op outputs relative to now, with worst-case rows mixed in.
import type { Shot } from "./shots.manifest";

const ago = (min: number) => new Date(Date.now() - min * 60_000).toISOString();
const ahead = (min: number) => new Date(Date.now() + min * 60_000).toISOString();
const GiB = 1024 ** 3;
const MiB = 1024 ** 2;

const INSTALLS = [
  { id: "int_r2", kind: "r2", name: "Cloudflare R2 (eu)", enabled: true, scope: "org" },
  { id: "int_minio", kind: "s3", name: "MinIO on nas-01", enabled: true, scope: "org" },
  {
    id: "int_hf",
    kind: "hf_bucket",
    name: "Hugging Face acme/ket-backups-offsite-long-term-archive",
    enabled: true,
    scope: "org",
  },
];

const retention = {
  keep_last: 3,
  daily: 7,
  weekly: 4,
  monthly: 6,
  yearly: 0,
  include_manual: false,
};
const plan = (o: Record<string, unknown>): Record<string, unknown> => ({
  org_id: "org_acme",
  project_id: null,
  env_id: null,
  include: { analytics: "logical", objects: true, request_traces: false, keyring: false },
  compression: { algo: "zstd", level: 3 },
  encryption: "keyring",
  passphrase_set: false,
  timezone: "Europe/Rome",
  retention,
  verify: { after_upload: "header", deep_cron: "0 4 * * 0" },
  download_ttl_h: 24,
  enabled: true,
  next_verify_at: ahead(60 * 30),
  created_by: "member:mem_1",
  inserted_at: ago(60 * 24 * 90),
  updated_at: ago(60 * 24 * 3),
  ...o,
});

const PLANS = [
  plan({
    id: "bpl_nightly",
    name: "Nightly instance backup",
    scope: "instance",
    destination: { kind: "integration", integration_id: "int_r2" },
    schedule: "0 2 * * *",
    next_run_at: ahead(60 * 14),
    last_backup: {
      id: "bkp_n1",
      status: "ok",
      started_at: ago(60 * 10 + 41),
      finished_at: ago(60 * 10),
      processed_bytes: 21.8 * GiB,
    },
  }),
  plan({
    id: "bpl_hourly",
    name: "Hourly to MinIO",
    scope: "instance",
    destination: { kind: "integration", integration_id: "int_minio", prefix: "hourly" },
    schedule: "0 * * * *",
    retention: { ...retention, keep_last: 24 },
    next_run_at: ahead(23),
    last_backup: {
      id: "bkp_h1",
      status: "running",
      started_at: ago(4),
      finished_at: null,
      processed_bytes: null,
    },
  }),
  plan({
    id: "bpl_offsite",
    name: "Weekly offsite copy to the Hugging Face bucket for the long-term archive",
    scope: "instance",
    destination: { kind: "integration", integration_id: "int_hf" },
    schedule: "0 3 * * 0",
    encryption: "keyring+passphrase",
    passphrase_set: true,
    compression: { algo: "zstd", level: 19 },
    next_run_at: ahead(60 * 24 * 2),
    last_backup: {
      id: "bkp_o1",
      status: "failed",
      started_at: ago(60 * 24 * 5),
      finished_at: ago(60 * 24 * 5 - 3),
      processed_bytes: null,
    },
  }),
  plan({
    id: "bpl_manual",
    name: "Before upgrades",
    scope: "instance",
    destination: { kind: "download" },
    schedule: null,
    enabled: false,
    next_run_at: null,
    last_backup: null,
  }),
  plan({
    id: "bpl_org",
    name: "Org settings and members",
    scope: "org",
    destination: { kind: "integration", integration_id: "int_r2", prefix: "org" },
    schedule: "30 1 * * *",
    next_run_at: ahead(60 * 13),
    last_backup: {
      id: "bkp_g1",
      status: "ok",
      started_at: ago(60 * 11),
      finished_at: ago(60 * 11 - 1),
      processed_bytes: 3.2 * MiB,
    },
  }),
  plan({
    id: "bpl_app",
    name: "Mobile app (all environments)",
    scope: "project",
    project_id: "prj_app",
    destination: { kind: "integration", integration_id: "int_minio", prefix: "app" },
    schedule: "15 3 * * *",
    next_run_at: ahead(60 * 15),
    last_backup: {
      id: "bkp_a1",
      status: "ok_with_warnings",
      started_at: ago(60 * 9),
      finished_at: ago(60 * 9 - 6),
      processed_bytes: 1.4 * GiB,
    },
  }),
  plan({
    id: "bpl_prod",
    name: "Production every 6 hours",
    scope: "env",
    project_id: "prj_app",
    env_id: "env_production",
    destination: { kind: "integration", integration_id: "int_r2", prefix: "app-prod" },
    schedule: "0 */6 * * *",
    encryption: "passphrase",
    passphrase_set: true,
    next_run_at: ahead(90),
    last_backup: {
      id: "bkp_p1",
      status: "ok",
      started_at: ago(270),
      finished_at: ago(268),
      processed_bytes: 912 * MiB,
    },
  }),
];

const header = (o: Record<string, unknown> = {}) => ({
  formatVersion: 1,
  ketVersion: "1.4.0",
  processedHash: "sha256:9f2c4be1d07a63c1a57e0f5b3c2e8d91f4a6b70c25d8e3f1a9b6c4d2e7f80a13",
  rawHash: "sha256:41ab0c9e2f37d58a6b14c7e9f02d3a85b6c1e4f7a90d2b3c5e8f1a4d6b7c9e02",
  manifestHash: "sha256:77d0e3a1b5c9f24e6d8a0b3c7f1e5d92a4b6c8e0f2d4a6b8c0e2f4a6b8d0c2e4",
  compression: { compressed: true, compLevel: 3, compAlgo: "zstd" },
  encrypted: true,
  auth: "dek",
  consistency: "strict",
  scope: { kind: "instance" },
  schema: {
    appDbKind: "postgres",
    appDb: "20261130120000",
    analyticsKind: "clickhouse",
    analytics: 34,
  },
  contents: {
    appDb: { tables: 141, rows: 2_840_113 },
    analytics: { mode: "logical", tables: 41, rows: 913_004_512 },
    git: { repos: 3, objects: 18_233 },
    objects: { count: 51_022, bytes: 17.4 * GiB, missing: 0 },
    keyring: false,
    requestTraces: false,
  },
  encryption: {
    cipher: "aes-256-gcm-stream",
    chunkSize: 1_048_576,
    recipients: [{ type: "keyring", kid: "k2" }],
  },
  ...o,
});

const bk = (o: Record<string, unknown>): Record<string, unknown> => ({
  org_id: "org_acme",
  project_id: null,
  env_id: null,
  scope: "instance",
  plan_id: "bpl_nightly",
  source: "schedule",
  destination: { kind: "integration", integration_id: "int_r2" },
  consistency: "strict",
  verify_level: "header",
  verify_status: "ok",
  error: null,
  created_by: "system",
  ...o,
});

const BACKUPS = [
  bk({
    id: "bkp_h1",
    plan_id: "bpl_hourly",
    destination: { kind: "integration", integration_id: "int_minio" },
    status: "running",
    started_at: ago(4),
    finished_at: null,
    raw_bytes: null,
    processed_bytes: null,
    consistency: null,
    verify_status: null,
    header: null,
  }),
  bk({
    id: "bkp_n1",
    status: "ok",
    started_at: ago(60 * 10 + 41),
    finished_at: ago(60 * 10),
    cut_at: ago(60 * 10 + 41),
    raw_bytes: 89.5 * GiB,
    processed_bytes: 21.8 * GiB,
    location: "ket/instance/2026/12/bkp_01jf3s8m4kq2t9x7n4k5m3w2ab.ketbak",
    verified_at: ago(60 * 10),
    header: header(),
  }),
  bk({
    id: "bkp_p1",
    scope: "env",
    project_id: "prj_app",
    env_id: "env_production",
    plan_id: "bpl_prod",
    status: "ok",
    started_at: ago(270),
    finished_at: ago(268),
    raw_bytes: 3.1 * GiB,
    processed_bytes: 912 * MiB,
    header: header({ scope: { kind: "env" } }),
  }),
  bk({
    id: "bkp_a1",
    scope: "project",
    project_id: "prj_app",
    plan_id: "bpl_app",
    destination: { kind: "integration", integration_id: "int_minio" },
    status: "ok_with_warnings",
    consistency: "fuzzy",
    started_at: ago(60 * 9),
    finished_at: ago(60 * 9 - 6),
    raw_bytes: 5.6 * GiB,
    processed_bytes: 1.4 * GiB,
    header: header({ scope: { kind: "project" } }),
  }),
  bk({
    id: "bkp_g1",
    scope: "org",
    plan_id: "bpl_org",
    status: "ok",
    started_at: ago(60 * 11),
    finished_at: ago(60 * 11 - 1),
    raw_bytes: 14 * MiB,
    processed_bytes: 3.2 * MiB,
    header: header({ scope: { kind: "org" } }),
  }),
  bk({
    id: "bkp_o1",
    plan_id: "bpl_offsite",
    destination: { kind: "integration", integration_id: "int_hf" },
    status: "failed",
    started_at: ago(60 * 24 * 5),
    finished_at: ago(60 * 24 * 5 - 3),
    raw_bytes: null,
    processed_bytes: null,
    consistency: null,
    verify_status: null,
    header: null,
    error:
      "hf_bucket: the bucket acme/ket-backups-offsite does not exist or the token cannot write to it (403)",
  }),
  bk({
    id: "bkp_m1",
    plan_id: null,
    source: "manual",
    destination: { kind: "download" },
    status: "ok",
    started_at: ago(60 * 24 * 6),
    finished_at: ago(60 * 24 * 6 - 38),
    raw_bytes: 88.1 * GiB,
    processed_bytes: 88.1 * GiB,
    verify_status: "failed",
    verify_level: "full",
    header: header({
      compression: { compressed: false, compLevel: 0, compAlgo: "none" },
      encrypted: false,
      encryption: undefined,
    }),
  }),
  bk({
    id: "bkp_x1",
    plan_id: "bpl_nightly",
    status: "expired",
    started_at: ago(60 * 24 * 40),
    finished_at: ago(60 * 24 * 40 - 39),
    raw_bytes: 81 * GiB,
    processed_bytes: 19.9 * GiB,
    verify_status: null,
    header: header(),
  }),
  bk({
    id: "bkp_u1",
    plan_id: null,
    source: "upload",
    destination: { kind: "staging" },
    status: "ok",
    started_at: ago(60 * 24 * 2),
    finished_at: ago(60 * 24 * 2 - 9),
    raw_bytes: null,
    processed_bytes: 2.2 * GiB,
    verify_status: "no_key",
    header: header(),
  }),
];

const REPORT = {
  scope: { kind: "env", org_id: "org_acme", project_id: "prj_app", env_id: "env_staging" },
  backup: { id: "bkp_p1", auth: "verified", cut_at: ago(270) },
  schema: { steps: [{ step: "load", expand_only: ["20261201090000", "20261202110000"] }] },
  tables: {
    "app_db/flags": { backup: 1284, kept: 412, target_before: 409 },
    "app_db/flag_revisions": { backup: 18_022, kept: 6_115, target_before: 6_090 },
    "app_db/environments": { backup: 3, kept: 1, target_before: 1 },
    "app_db/scripts": { backup: 210, kept: 71, target_before: 71 },
    "app_db/audit_entries": { backup: 412_884, kept: 140_002, target_before: 141_377 },
    "analytics/events": { backup: 913_004_512, kept: 301_998_004, target_before: 302_120_877 },
    "analytics/persons": { backup: 2_400_119, kept: 810_442, target_before: 810_442 },
  },
  counts: { rows: 302_955_047, tables: 7, objects: 8_120 },
  objects: { restored: 8_120, bytes: 2.1 * GiB, missing: 3 },
  config: { differs: ["KET_PUBLIC_URL", "KET_SMTP"] },
  warnings: [
    "analytics restored from clickhouse into duckdb: rollups were rebuilt from the base rows",
  ],
  mismatches: [],
  pre_restore_backup_id: null,
};

const RESTORES = [
  {
    id: "rst_02",
    backup_id: "bkp_p1",
    org_id: "org_acme",
    mode: "replace",
    status: "running",
    target_scope: { kind: "env", project_id: "prj_app", env_id: "env_staging" },
    started_at: ago(6),
    finished_at: null,
    report: null,
    created_by: "member:mem_1",
  },
  {
    id: "rst_01",
    backup_id: "bkp_p1",
    org_id: "org_acme",
    mode: "dry_run",
    status: "ok",
    target_scope: { kind: "env", project_id: "prj_app", env_id: "env_staging" },
    started_at: ago(14),
    finished_at: ago(12),
    report: REPORT,
    created_by: "member:mem_1",
  },
  {
    id: "rst_00",
    backup_id: null,
    source: { url: "s3://acme-backups/ket/instance/2026/11/bkp_01jd.ketbak" },
    org_id: "org_acme",
    mode: "empty",
    status: "failed",
    error:
      "backup_schema_too_new: the backup was made by a newer Ket (schema 20261210000000); upgrade Ket first",
    target_scope: { kind: "instance" },
    started_at: ago(60 * 24 * 9),
    finished_at: ago(60 * 24 * 9 - 1),
    report: null,
    created_by: "member:mem_1",
  },
];

const MAINTENANCE = {
  instance: null,
  envs: {
    env_staging: {
      by: "restore:rst_02",
      since: ago(6),
      reason: "Restoring staging from the production backup",
    },
  },
  retry_after: 60,
};

const inScope = (i: Record<string, unknown>, row: Record<string, unknown>) =>
  (!i.scope || row.scope === i.scope) && (!i.for_project_id || row.project_id === i.for_project_id);

const OPS = {
  "integrations.list": { integrations: INSTALLS, next: null },
  "backup_plans.list": (i: Record<string, unknown>) => ({
    plans: PLANS.filter((p) => inScope(i, p)),
    next: null,
  }),
  "backups.list": (i: Record<string, unknown>) => ({
    backups: BACKUPS.filter((b) => inScope(i, b)),
    next: null,
  }),
  "backups.get": (i: Record<string, unknown>) =>
    BACKUPS.find((b) => b.id === i.backup_id) ?? BACKUPS[1],
  "restores.list": { restores: RESTORES, next: null },
  "restores.get": (i: Record<string, unknown>) =>
    RESTORES.find((r) => r.id === i.restore_id) ?? RESTORES[1],
  "restores.create": () => RESTORES[1],
  "maintenance.get": MAINTENANCE,
};

const tab = (name: string) => async (page: import("@playwright/test").Page) => {
  await page.getByRole("tab", { name }).click();
};

export const BACKUP_SHOTS: Shot[] = [
  { area: "backups", name: "admin-plans", route: "/admin/backups", ops: OPS },
  { area: "backups", name: "admin-runs", route: "/admin/backups", ops: OPS, play: tab("Runs") },
  {
    area: "backups",
    name: "admin-run-drawer",
    route: "/admin/backups",
    ops: OPS,
    play: async (page) => {
      await page.getByRole("tab", { name: "Runs" }).click();
      await page.getByRole("row").filter({ hasText: "Nightly instance backup" }).first().click();
      await page.getByRole("dialog").getByText("Contents").waitFor();
    },
  },
  {
    area: "backups",
    name: "admin-restores",
    route: "/admin/backups",
    ops: OPS,
    play: tab("Restores"),
  },
  {
    area: "backups",
    name: "admin-restore-report",
    route: "/admin/backups",
    ops: OPS,
    play: async (page) => {
      await page.getByRole("tab", { name: "Restores" }).click();
      await page.getByRole("row").filter({ hasText: "Dry run" }).first().click();
      await page.getByRole("dialog").getByText("app_db/flags").waitFor();
    },
  },
  {
    area: "backups",
    name: "admin-maintenance",
    route: "/admin/backups",
    ops: {
      ...OPS,
      "maintenance.get": {
        ...MAINTENANCE,
        instance: { by: "member:mem_1", since: ago(3), reason: "Moving the data volume" },
      },
    },
    play: tab("Maintenance"),
  },
  {
    area: "backups",
    name: "plan-editor",
    route: "/admin/backups",
    ops: OPS,
    play: async (page) => {
      await page.getByRole("button", { name: "New plan" }).first().click();
      await page.getByRole("combobox", { name: "Encryption" }).click();
      await page.getByRole("option", { name: "Keyring and passphrase" }).click();
      await page.getByTestId("cron-preview").waitFor();
    },
  },
  {
    area: "backups",
    name: "plan-editor-edit",
    route: "/admin/backups",
    ops: OPS,
    play: async (page) => {
      await page.getByRole("row").filter({ hasText: "Hourly to MinIO" }).first().click();
      await page.getByTestId("retention-preview").waitFor();
    },
  },
  {
    area: "backups",
    name: "restore-dry-run",
    route: "/admin/backups",
    ops: OPS,
    play: async (page) => {
      await page.getByRole("button", { name: "Restore", exact: true }).first().click();
      const d = page.getByRole("dialog");
      await d.getByRole("combobox", { name: "Backup" }).click();
      await page.getByRole("option").first().click();
      await d.getByRole("button", { name: "Next" }).click();
      await d.getByRole("button", { name: "Next" }).click();
      await d.getByRole("button", { name: "Start dry run" }).click();
      await d.getByText("app_db/flags").waitFor();
    },
  },
  {
    area: "backups",
    name: "restore-upload",
    route: "/admin/backups",
    ops: OPS,
    play: async (page) => {
      await page.getByRole("button", { name: "More actions" }).first().click();
      await page.getByRole("menuitem", { name: "Upload a backup…" }).click();
      await page.getByRole("dialog").getByText("Choose a .ketbak file").waitFor();
    },
  },
  { area: "backups", name: "org", route: "/acme/settings/backups", ops: OPS },
  { area: "backups", name: "project", route: "/acme/app/production/settings/backups", ops: OPS },
  {
    area: "backups",
    name: "project-maintenance",
    route: "/acme/app/production/settings/backups",
    ops: OPS,
    play: tab("Maintenance"),
  },
  {
    area: "backups",
    name: "empty",
    route: "/acme/settings/backups",
    ops: {
      ...OPS,
      "backup_plans.list": { plans: [], next: null },
      "backups.list": { backups: [], next: null },
      "restores.list": { restores: [], next: null },
      "integrations.list": { integrations: [], next: null },
    },
  },
];
