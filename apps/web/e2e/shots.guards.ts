// Errors with their cause and fix, a server that stopped answering, and the questions before a deletion (#616, area
// `guards`). Causes and fixes are the server's own (docs/reference/data/errors.json).
import { readFileSync } from "node:fs";
import type { Fix } from "@ket/api";
import { mockError } from "@ket/api/mock";
import type { Page } from "@playwright/test";
import type { Shot } from "./shots.manifest";

const AREA = "guards";
const p = "/acme/app/production";

const { errors } = JSON.parse(
  readFileSync(new URL("../../../docs/reference/data/errors.json", import.meta.url), "utf8"),
) as { errors: { code: string; status: number; cause: string; fix: Fix }[] };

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
    name: "error-no-access",
    route: `${p}/secrets`,
    ops: { "secrets.list": fail("unavailable", "The app database does not answer") },
    waitFor: "The app database does not answer",
  },
  {
    area: AREA,
    name: "unreachable",
    route: `${p}/cohorts`,
    ops: cohorts,
    play: async (page) => {
      await page.route("**/api/v1/**", (r) => r.abort("connectionrefused"));
      await page.getByRole("link", { name: "Flags", exact: true }).first().click();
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
    name: "confirm-failed",
    route: `${p}/secrets`,
    ops: { ...secrets, "secrets.delete": fail("unavailable", "The app database does not answer") },
    play: async (page) => {
      await menu("STRIPE_API_KEY", "Delete")(page);
      const dialog = page.locator("[data-slot=alert-dialog-popup]");
      const typed = dialog.getByRole("textbox");
      if (await typed.count()) await typed.fill("STRIPE_API_KEY");
      await dialog.getByRole("button", { name: /Delete/ }).click();
      await dialog.getByText("The app database does not answer").waitFor();
    },
  },
];
