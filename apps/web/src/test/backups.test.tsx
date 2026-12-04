// Backup screens (13 §11) against the mocked API: the plan editor's cron and retention previews and the restore
// wizard, which asks to type the scope's slug before it restores.
import { waitFor, within } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import type { OpName } from "@/lib/api";
import type { Me } from "@/lib/session";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

const PERMS = [
  "backups:read",
  "backups:write",
  "backups:delete",
  "backups:admin",
  "data:export",
  "integrations:read",
];

function owner(): Me {
  return me({
    orgs: [
      {
        ...org(
          "acme",
          [project("app", [env("production", "production"), env("staging", "staging")])],
          "owner",
        ),
        permissions: PERMS,
      },
    ],
  });
}

type Handler = (input: Record<string, unknown>) => unknown;
const api = (ops: Partial<Record<OpName, Handler>>) =>
  mockApi({ requests: signedIn(owner()), ops: { ...base, ...ops } });
const calls = (a: ReturnType<typeof api>, name: string) =>
  a.calls
    .filter((c) => c.kind === "op" && c.name === name)
    .map((c) => c.input as Record<string, unknown>);

const backup = {
  id: "bkp_1",
  scope: "project",
  org_id: "org_acme",
  project_id: "prj_app",
  env_id: null,
  plan_id: null,
  source: "manual",
  status: "ok",
  destination: { kind: "download" },
  started_at: "2026-12-03T02:00:00Z",
  finished_at: "2026-12-03T02:04:10Z",
  processed_bytes: 4_200_000,
  raw_bytes: 18_000_000,
  created_by: "member:mem_1",
  header: {
    formatVersion: 1,
    encrypted: true,
    auth: "dek",
    encryption: { recipients: [{ type: "keyring", kid: "k1" }] },
  },
};

const report = {
  tables: { "app_db/flags": { backup: 12, kept: 12, target_before: 10 } },
  counts: { rows: 12, tables: 1, objects: 0 },
  schema: { steps: [{ step: "load" }] },
  backup: { auth: "verified" },
  warnings: [],
  mismatches: [],
};

const base: Partial<Record<OpName, Handler>> = {
  "backup_plans.list": () => ({ plans: [], next: null }),
  "backups.list": () => ({ backups: [backup], next: null }),
  "backups.get": () => backup,
  "restores.list": () => ({ restores: [], next: null }),
  "maintenance.get": () => ({ instance: null, envs: {}, retry_after: 60 }),
  "integrations.list": () => ({ integrations: [], next: null }),
};

describe("backup plan editor", () => {
  it("previews the schedule and the kept files, and creates a project plan", async () => {
    const a = api({ "backup_plans.create": (i) => ({ id: "bpl_1", ...i }) });
    const { findAllByRole, findByLabelText, findByTestId, findByText, user } = renderRoute(
      "/acme/app/production/settings/backups",
      { api: a },
    );
    // the first-run empty state carries the create button (the header one steps aside)
    await findByText("No backup plans");
    await user.click((await findAllByRole("button", { name: "New plan" }))[0]);
    const preview = await findByTestId("cron-preview");
    expect(preview.textContent).toContain("Every day at 02:00");
    expect(within(preview).getAllByRole("listitem")).toHaveLength(3);
    expect((await findByTestId("retention-preview")).textContent).toMatch(
      /Keeps \d+ backups after a year/,
    );

    const cron = await findByLabelText(/Cron schedule/);
    await user.clear(cron);
    expect((await findByTestId("retention-preview")).textContent).toBe(
      "Manual runs are kept until deleted",
    );

    await user.type(await findByLabelText("Name"), "Nightly");
    // the default keyring encryption needs no passphrase
    await user.click(await within(document.body).findByRole("button", { name: "Create plan" }));
    await waitFor(() => expect(calls(a, "backup_plans.create")).toHaveLength(1));
    expect(calls(a, "backup_plans.create")[0]).toMatchObject({
      org_id: "org_acme",
      scope: "project",
      project_id: "prj_app",
      name: "Nightly",
      schedule: null,
      encryption: "keyring",
      destination: { kind: "download" },
      retention: {
        keep_last: 3,
        daily: 7,
        weekly: 4,
        monthly: 6,
        yearly: 0,
        include_manual: false,
      },
    });
  });

  it("a passphrase plan waits until the shown passphrase is saved", async () => {
    const a = api({ "backup_plans.create": (i) => ({ id: "bpl_1", ...i }) });
    const { findAllByRole, findByLabelText, findByRole, findByText, user } = renderRoute(
      "/acme/app/production/settings/backups",
      { api: a },
    );
    // the first-run empty state carries the create button (the header one steps aside)
    await findByText("No backup plans");
    await user.click((await findAllByRole("button", { name: "New plan" }))[0]);
    await user.type(await findByLabelText("Name"), "Offsite");
    await user.click(await findByRole("combobox", { name: "Encryption" }));
    await user.click(await findByRole("option", { name: "Passphrase" }));
    expect(await findByText(/shown only once/)).toBeTruthy();
    await user.click(await findByRole("button", { name: "Create plan" }));
    expect(await findByText("Confirm that you saved the passphrase")).toBeTruthy();
    expect(calls(a, "backup_plans.create")).toHaveLength(0);
    await user.click(await findByRole("checkbox", { name: "I saved the passphrase" }));
    await user.click(await findByRole("button", { name: "Create plan" }));
    await waitFor(() => expect(calls(a, "backup_plans.create")).toHaveLength(1));
    const sent = calls(a, "backup_plans.create")[0];
    expect(sent.encryption).toBe("passphrase");
    expect(String(sent.passphrase)).toMatch(/^[a-z2-9]{5}(-[a-z2-9]{5}){5}$/);
  });
});

describe("restore wizard", () => {
  it("dry-runs, then restores only after the project slug is typed", async () => {
    let n = 0;
    const a = api({
      "restores.create": (i) => ({
        id: `rst_${++n}`,
        mode: i.mode,
        status: "validating",
        started_at: "2026-12-04T10:00:00Z",
        created_by: "m",
      }),
      "restores.get": (i) => ({
        id: i.restore_id,
        mode: i.restore_id === "rst_1" ? "dry_run" : "replace",
        status: "ok",
        report,
        started_at: "2026-12-04T10:00:00Z",
        created_by: "m",
      }),
    });
    const { findByRole, findAllByRole, findByText, findByLabelText, user } = renderRoute(
      "/acme/app/production/settings/backups",
      { api: a },
    );
    await user.click((await findAllByRole("button", { name: "Restore" }))[0]);
    const dialog = await findByRole("dialog");
    await user.click(await within(dialog).findByRole("combobox", { name: "Backup" }));
    await user.click(await findByRole("option", { name: /APP/ }));
    await user.click(within(dialog).getByRole("button", { name: "Next" }));
    expect(await findByText("This backup opens with the server's keyring.")).toBeTruthy();
    await user.click(within(dialog).getByRole("button", { name: "Next" }));
    await user.click(await findByRole("button", { name: "Start dry run" }));
    expect(await within(dialog).findByText("app_db/flags")).toBeTruthy();
    expect(calls(a, "restores.create")[0]).toMatchObject({
      backup_id: "bkp_1",
      mode: "dry_run",
      scope: "project",
      project_id: "prj_app",
    });
    await user.click(within(dialog).getByRole("button", { name: "Next" }));
    await user.click(within(dialog).getByRole("button", { name: "Next" }));
    const restore = within(dialog).getByRole("button", { name: "Restore" });
    expect((restore as HTMLButtonElement).disabled).toBe(true);
    const typed = await findByLabelText(/Type app to confirm/i);
    await user.type(typed, "ap");
    expect((restore as HTMLButtonElement).disabled).toBe(true);
    await user.type(typed, "p");
    expect((restore as HTMLButtonElement).disabled).toBe(false);
    await user.click(restore);
    await waitFor(() => expect(calls(a, "restores.create")).toHaveLength(2));
    expect(calls(a, "restores.create")[1]).toMatchObject({
      backup_id: "bkp_1",
      mode: "replace",
      scope: "project",
      project_id: "prj_app",
    });
  });

  it("forgets the dry run when the source changes, and offers the auth-none opt-in for a URL", async () => {
    let n = 0;
    const a = api({
      "restores.create": (i) => ({
        id: `rst_${++n}`,
        mode: i.mode,
        status: "validating",
        started_at: "2026-12-04T10:00:00Z",
        created_by: "m",
      }),
      "restores.get": (i) => ({
        id: i.restore_id,
        mode: "dry_run",
        status: "ok",
        report,
        started_at: "2026-12-04T10:00:00Z",
        created_by: "m",
      }),
    });
    const { findByRole, findAllByRole, user } = renderRoute(
      "/acme/app/production/settings/backups",
      { api: a },
    );
    await user.click((await findAllByRole("button", { name: "Restore" }))[0]);
    const dialog = await findByRole("dialog");
    const button = (name: string) => within(dialog).getByRole("button", { name });
    await user.click(await within(dialog).findByRole("combobox", { name: "Backup" }));
    await user.click(await findByRole("option", { name: /APP/ }));
    await user.click(button("Next"));
    await user.click(button("Next"));
    await user.click(await findByRole("button", { name: "Start dry run" }));
    expect(await within(dialog).findByText("Verified")).toBeTruthy();
    expect((button("Next") as HTMLButtonElement).disabled).toBe(false);
    await user.click(button("Back"));
    await user.click(button("Back"));
    await user.click(within(dialog).getByRole("tab", { name: "Destination URL" }));
    await user.type(within(dialog).getByRole("textbox"), "s3://b/bkp_2.ketbak");
    await user.click(button("Next"));
    await user.click(
      within(dialog).getByRole("checkbox", {
        name: "Restore although the file's header is not authenticated",
      }),
    );
    await user.click(button("Next"));
    expect(await within(dialog).findByRole("button", { name: "Start dry run" })).toBeTruthy();
    expect((button("Next") as HTMLButtonElement).disabled).toBe(true);
    await user.click(button("Start dry run"));
    await waitFor(() => expect(calls(a, "restores.create")).toHaveLength(2));
    expect(calls(a, "restores.create")[1]).toMatchObject({
      url: "s3://b/bkp_2.ketbak",
      accept_unauthenticated: true,
      mode: "dry_run",
    });
  });
});
