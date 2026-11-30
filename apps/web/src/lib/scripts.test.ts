import { describe, expect, it, vi } from "vitest";
import type { Api } from "./api";
import {
  buildVersion,
  gitKindFromUrl,
  jsonProblems,
  manifestHooks,
  parseValue,
  versionInput,
  versionKey,
} from "./scripts";

describe("lib/scripts", () => {
  it("names the git provider from the remote host only", () => {
    expect(gitKindFromUrl("https://github.com/acme/gitlab-mirror.git")).toBe("github");
    expect(gitKindFromUrl("https://gitlab.com/acme/app.git")).toBe("gitlab");
    expect(gitKindFromUrl("https://gitlab.acme.io/app.git")).toBe("gitlab");
    expect(gitKindFromUrl("https://codeberg.org/acme/app.git")).toBe("gitea");
    expect(gitKindFromUrl("ssh://git@gitea.acme.io/app.git")).toBe("gitea");
    expect(gitKindFromUrl("https://git.company.com/acme/github-tools.git")).toBeNull();
    expect(gitKindFromUrl("not a url")).toBeNull();
  });

  it("splits editor files into a version build input", () => {
    expect(
      versionInput({
        "index.ts": "a",
        "lib/x.js": "b",
        "package.json": '{"dependencies":{"zod":"^3"}}',
        "script.json": '{"name":"x","entry":"main.ts"}',
        "ket.lock": "{}",
        "README.md": "c",
      }),
    ).toEqual({
      files: { "index.ts": "a", "lib/x.js": "b" },
      package_json: { dependencies: { zod: "^3" } },
      entry: "main.ts",
    });
  });

  it("builds the env version key from the bundle hash", () => {
    expect(versionKey({ id: "scv_1", bundle_sha256: "abcdef0123456789ff" }, "env_1")).toBe(
      "scv_1:abcdef012345:env_1",
    );
    expect(versionKey({ id: "scv_1", bundle_sha256: null }, "env_1")).toBeNull();
  });

  it("parses config values by type", () => {
    expect(parseValue("number", "12")).toEqual({ ok: true, value: 12 });
    expect(parseValue("number", "")).toEqual({ ok: false });
    expect(parseValue("boolean", "true")).toEqual({ ok: true, value: true });
    expect(parseValue("boolean", "yes")).toEqual({ ok: false });
    expect(parseValue("json", '{"a":1}')).toEqual({ ok: true, value: { a: 1 } });
    expect(parseValue("json", "{")).toEqual({ ok: false });
    expect(parseValue("string", "x")).toEqual({ ok: true, value: "x" });
  });

  it("reads the manifest's hook ids", () => {
    expect(manifestHooks({ manifest: { hooks: [{ id: "crash.report" }, {}] } })).toEqual([
      "crash.report",
    ]);
    expect(manifestHooks(undefined)).toEqual([]);
  });

  it("reports malformed package.json / script.json instead of building without them", async () => {
    expect(jsonProblems({ "index.ts": "x", "package.json": '{"a":1}' })).toEqual([]);
    expect(jsonProblems({ "package.json": "{", "script.json": "[]" }).map((d) => d.file)).toEqual([
      "package.json",
      "script.json",
    ]);
    const op = vi.fn();
    const v = await buildVersion({ op } as unknown as Api, "prj", "scr", { "package.json": "{" });
    expect(v.status).toBe("failed");
    expect(v.diagnostics?.[0]).toMatchObject({ file: "package.json", line: 1 });
    expect(op).not.toHaveBeenCalled();
  });

  it("a build still running after the wait loop resolves as building, not failed", async () => {
    const op = vi.fn(async () => ({ id: "scv_1", status: "building" }));
    const v = await buildVersion({ op } as unknown as Api, "prj", "scr", { "index.ts": "x" });
    expect(v.status).toBe("building");
    expect(op).toHaveBeenCalledTimes(7);
  });
});
