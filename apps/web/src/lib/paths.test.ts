import { describe, expect, it } from "vitest";
import { env, me, org, project } from "@/test/api";
import { defaultEnv, homePath, RESERVED, rememberEnv, safeNext, switchEnvPath } from "./paths";

describe("switchEnvPath (08 §2.5)", () => {
  it.each([
    ["/acme/app/prod", "/acme/app/staging"],
    ["/acme/app/prod/flags/new-ui", "/acme/app/staging/flags/new-ui"],
    ["/acme/app/prod/scripts/scr_1/versions", "/acme/app/staging/scripts/scr_1/versions"],
    ["/acme/app/prod/events/definitions/signup", "/acme/app/staging/events/definitions/signup"],
    ["/acme/app/prod/insights/ins_1", "/acme/app/staging/insights"],
    ["/acme/app/prod/users/usr_1", "/acme/app/staging/users"],
    ["/acme/app/prod/events/live", "/acme/app/staging/events/live"],
    ["/acme/app/prod/ai/requests/air_1", "/acme/app/staging/ai/requests"],
    ["/acme/app/prod/settings/general", "/acme/app/staging/settings/general"],
    ["/acme/app/prod/settings/keys/key_1", "/acme/app/staging/settings/keys"],
    ["/acme/app/prod/messaging/templates/receipt", "/acme/app/staging/messaging/templates/receipt"],
    ["/acme/app/prod/messaging/crm/asy_1", "/acme/app/staging/messaging/crm"],
    ["/acme/app/prod/offers/ofr_1", "/acme/app/staging/offers/ofr_1"],
  ])("%s → %s", (from, to) => expect(switchEnvPath(from, "staging")).toBe(to));
});

describe("env memory", () => {
  it("prefers the last env, then production, then the first", () => {
    const p = project("app", [env("dev"), env("production", "production")]);
    const o = org("acme", [p]);
    expect(defaultEnv(o, p)?.slug).toBe("production");
    rememberEnv("acme", "app", "dev");
    expect(defaultEnv(o, p)?.slug).toBe("dev");
    expect(homePath([o])).toBe("/acme/app/dev");
  });

  it("goes to the first visible env, or the org, or nowhere", () => {
    expect(homePath(me().orgs)).toBe("/acme/app/production");
    expect(homePath([org("solo", [])])).toBe("/solo");
    expect(homePath([])).toBeNull();
  });
});

describe("safeNext", () => {
  it.each([
    ["/acme/app/prod?x=1", "/acme/app/prod?x=1"],
    ["//evil.example", "/"],
    ["/\\evil.example", "/"],
    ["https://evil.example", "/"],
    [undefined, "/"],
  ])("%s → %s", (v, want) => expect(safeNext(v)).toBe(want));

  it("reserves the dashboard's first segments", () => {
    for (const s of ["login", "admin", "api", "account", "setup", "s"])
      expect(RESERVED.has(s)).toBe(true);
  });
});
