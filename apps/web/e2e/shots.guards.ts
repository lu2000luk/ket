// Errors with their cause and fix, a server that stopped answering, and the questions before a deletion (#616, area
// `guards`). Causes and fixes are the server's own (docs/reference/data/errors.json).
import type { Fix } from "@ket/api";
import { mockError } from "@ket/api/mock";
import type { Page } from "@playwright/test";
import data from "../../../docs/reference/data/errors.json" with { type: "json" };
import { flagOps } from "./flags.fixtures";
import type { Shot } from "./shots.manifest";

const AREA = "guards";
const p = "/acme/app/production";

const errors = data.errors as { code: string; status: number; cause: string; fix: Fix }[];

const fail = (code: string, message: string) => () => {
  const e = errors.find((x) => x.code === code);
  throw mockError(code, message, { status: e?.status, cause: e?.cause, fix: e?.fix });
};

const secrets = {
  "secrets.list": {
    secrets: ["STRIPE_API_KEY", "RESEND_API_KEY"].map((name, i) => ({
      name,
      envs: ["env_production", "env_staging"],
      created_at: "2026-10-02T09:00:00Z",
      updated_at: `2026-11-1${i}T09:00:00Z`,
    })),
    next: null,
  },
};
const cohorts = {
  "cohorts.list": {
    cohorts: [
      {
        id: "coh_pro",
        name: "Paying teams",
        kind: "dynamic",
        size: 1284,
        updated_at: "2026-11-20T09:00:00Z",
      },
    ],
    next: null,
  },
};
const menu = (row: string | RegExp, item: string) => async (page: Page) => {
  await page.getByText(row).first().click({ button: "right" });
  await page.getByRole("menuitem", { name: item }).click();
  await page.locator("[data-slot=alert-dialog-popup]").waitFor();
};

export const GUARD_SHOTS: Shot[] = [
  {
    area: AREA,
    name: "error-list",
    route: `${p}/cohorts`,
    ops: { "cohorts.list": fail("query_timeout", "The query took longer than 30 seconds") },
    waitFor: "The query took longer than 30 seconds",
  },
  {
    area: AREA,
    name: "error-unavailable",
    route: `${p}/cohorts`,
    ops: { "cohorts.list": fail("unavailable", "The app database does not answer") },
    waitFor: "The app database does not answer",
  },
  {
    area: AREA,
    name: "unreachable",
    route: `${p}/cohorts`,
    ops: cohorts,
    play: async (page) => {
      await page.route("**/api/v1/**", (r) => r.abort("connectionrefused"));
      await page.evaluate(() => window.dispatchEvent(new Event("offline")));
      await page
        .getByText(/^Ket cannot be reached at/)
        .first()
        .waitFor();
      await page.waitForTimeout(2_500);
    },
  },
  {
    area: AREA,
    name: "confirm",
    route: `${p}/cohorts`,
    ops: cohorts,
    play: menu("Paying teams", "Delete"),
  },
  {
    area: AREA,
    name: "error-toast",
    route: `${p}/secrets`,
    ops: { ...secrets, "secrets.delete": fail("unavailable", "The app database does not answer") },
    play: async (page) => {
      await page.getByRole("button", { name: "Delete secret STRIPE_API_KEY" }).click();
      const dialog = page.locator("[data-slot=alert-dialog-popup]");
      await dialog.getByRole("textbox").fill("STRIPE_API_KEY");
      await dialog.getByRole("button", { name: "Delete" }).click();
      await page.getByText("The app database does not answer").first().waitFor();
    },
  },
  {
    area: AREA,
    name: "confirm-failed",
    route: `${p}/flags?view=stale`,
    ops: { ...flagOps, "flags.archive": fail("conflict", "An experiment runs on this flag") },
    play: async (page) => {
      await page
        .getByRole("button", { name: /^Archive / })
        .first()
        .click();
      const dialog = page.locator("[data-slot=alert-dialog-popup]");
      await dialog.getByRole("button", { name: "Archive" }).click();
      await dialog.getByText("An experiment runs on this flag").waitFor();
    },
  },
];
