import { describe, expect, it } from "vitest";
import { fillHours } from "@/components/keys/usage-chart";
import { env, org, project } from "@/test/api";
import {
  emptyRow,
  expiresAt,
  fitsMatrix,
  grantLabel,
  grantsToRows,
  keyState,
  matrixProblem,
  parseList,
  rowProblem,
  rowsToGrants,
  sameGrants,
} from "./keys";

const acme = org("acme", [
  project("app", [env("production", "production"), env("staging", "staging")]),
  project("web", [env("dev")]),
]);

describe("grant matrix", () => {
  it("turns rows into grants: everywhere, projects, envs outside the checked projects, name patterns", () => {
    const rows = [
      { ...emptyRow(), subject: "perm:flags:write", envs: ["env_staging"] },
      { ...emptyRow(), subject: "role:developer", all: true },
      {
        ...emptyRow(),
        subject: "perm:scripts:deploy",
        projects: ["prj_app"],
        envs: ["env_staging", "env_dev"],
        matcher: "script" as const,
        patterns: "checkout-*, cart-*",
      },
      { ...emptyRow(), subject: "", all: true },
      { ...emptyRow(), subject: "perm:flags:read" },
    ];
    expect(rowsToGrants(rows, acme)).toEqual([
      { perm: "flags:write", envs: ["env_staging"] },
      { role: "developer", projects: "*" },
      {
        perm: "scripts:deploy",
        projects: ["prj_app"],
        match: { script: ["checkout-*", "cart-*"] },
      },
      { perm: "scripts:deploy", envs: ["env_dev"], match: { script: ["checkout-*", "cart-*"] } },
    ]);
  });

  it("reads stored grants back into rows, merging the same subject and pattern", () => {
    const rows = grantsToRows([
      { perm: "scripts:deploy", projects: ["prj_app"], match: { script: "checkout-*" } },
      { perm: "scripts:deploy", envs: ["env_dev"], match: { script: "checkout-*" } },
      { role: "viewer", envs: "*" },
    ]);
    expect(rows).toEqual([
      {
        subject: "perm:scripts:deploy",
        all: false,
        projects: ["prj_app"],
        envs: ["env_dev"],
        matcher: "script",
        patterns: "checkout-*",
      },
      { ...emptyRow(), subject: "role:viewer", all: true },
    ]);
    expect(rowsToGrants(rows, acme)).toEqual([
      { perm: "scripts:deploy", projects: ["prj_app"], match: { script: "checkout-*" } },
      { perm: "scripts:deploy", envs: ["env_dev"], match: { script: "checkout-*" } },
      { role: "viewer", projects: "*" },
    ]);
    expect(grantsToRows(null)).toEqual([]);
  });

  it("labels grants with project and environment names", () => {
    expect(grantLabel({ perm: "flags:write", envs: ["env_staging"] }, acme)).toBe(
      "flags:write on APP · Staging",
    );
    expect(grantLabel({ role: "developer", projects: "*", match: { flag: "a-*" } }, acme)).toBe(
      "role developer on everywhere (flag a-*)",
    );
  });
});

describe("helpers", () => {
  const now = new Date("2026-11-22T00:00:00Z");
  it("expiry: days from now, a date's end, never", () => {
    expect(expiresAt("90", "", now)).toBe("2027-02-20T00:00:00.000Z");
    expect(expiresAt("custom", "2027-01-31", now)).toBe("2027-01-31T23:59:59.000Z");
    expect(expiresAt("never", "", now)).toBeNull();
  });

  it("lists, states", () => {
    expect(parseList(" 10.0.0.0/8\n\n203.0.113.7, ::1 ")).toEqual([
      "10.0.0.0/8",
      "203.0.113.7",
      "::1",
    ]);
    const k = { revoked_at: null, expires_at: "2026-11-21T00:00:00Z" } as never;
    expect(keyState(k, now.getTime())).toBe("expired");
    expect(keyState({ revoked_at: "x", expires_at: null } as never)).toBe("revoked");
    expect(keyState({ revoked_at: null, expires_at: null } as never)).toBe("active");
  });
});

describe("incomplete rows and grant comparison", () => {
  it("names what a half-filled row is missing; an untouched row is fine", () => {
    expect(rowProblem(emptyRow())).toBeNull();
    expect(rowProblem({ ...emptyRow(), subject: "perm:flags:read" })).toBe("keys.row_needs_scope");
    expect(rowProblem({ ...emptyRow(), all: true })).toBe("keys.row_needs_subject");
    const scoped = { ...emptyRow(), subject: "perm:scripts:deploy", all: true };
    expect(rowProblem({ ...scoped, matcher: "script" })).toBe("keys.row_needs_pattern");
    expect(rowProblem({ ...scoped, matcher: "script", patterns: " , " })).toBe(
      "keys.row_needs_pattern",
    );
    expect(rowProblem({ ...scoped, patterns: "a-*" })).toBe("keys.row_needs_matcher");
    expect(rowProblem({ ...scoped, matcher: "script", patterns: "a-*" })).toBeNull();
    expect(matrixProblem([scoped, { ...emptyRow(), subject: "perm:flags:read" }])).toMatch(
      /^Row 2: /,
    );
  });

  it("compares grants by meaning and spots grants the matrix cannot show", () => {
    expect(
      sameGrants(
        [{ perm: "a:b", match: { flag: "x" }, envs: ["e2", "e1"] }],
        [{ envs: ["e1", "e2"], match: { flag: ["x"] }, perm: "a:b" }],
      ),
    ).toBe(true);
    expect(sameGrants([{ perm: "a:b", projects: "*" }], [{ perm: "a:c", projects: "*" }])).toBe(
      false,
    );
    expect(fitsMatrix([{ perm: "flags:write", envs: ["env_staging"] }], acme)).toBe(true);
    expect(
      fitsMatrix([{ perm: "flags:write", projects: "*", match: { flag: "a", script: "b" } }], acme),
    ).toBe(false);
  });

  it("fills silent hours with zero", () => {
    expect(
      fillHours([
        { hour: "2026-11-21T09:00:00Z", calls: 2, errors: 0 },
        { hour: "2026-11-21T12:00:00Z", calls: 1, errors: 1 },
      ]).map((p) => p.calls),
    ).toEqual([2, 0, 0, 1]);
    expect(fillHours([])).toEqual([]);
  });
});
