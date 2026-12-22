import { execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import * as grafana from "@grafana/data";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { KetDataSource } from "../src/datasource.ts";
import { suggestions } from "../src/QueryEditor.tsx";
import { ANNOTATION_KINDS, type KetQuery } from "../src/types.ts";
import { declaredParams, ketqlValue } from "../src/variables.ts";

const { variables, resources, answers } = grafana as unknown as typeof import("./grafana.tsx");
const root = path.resolve(import.meta.dirname, "..");
const ds = () => new KetDataSource({ uid: "u", type: "t", name: "Ket", jsonData: {} });
const run = (q: Partial<KetQuery>, scoped = {}) =>
  ds().applyTemplateVariables({ refId: "A", ...q }, scoped);

beforeEach(() => {
  Object.assign(variables, { plan: "pro", plans: ["pro", "o'brien"], kind: "deploy" });
});
afterEach(() => {
  for (const o of [variables, answers]) for (const k of Object.keys(o)) delete o[k];
  resources.length = 0;
});

describe("dashboard variables", () => {
  it("fills KetQL text without letting a value end its string", () => {
    variables.evil = "x' OR 1=1 --\\";
    const q = run({ queryType: "ketql", ketql: "WHERE a = '$evil' AND p IN ($plans)" });
    expect(q.ketql).toBe(`WHERE a = 'x\\' OR 1=1 --\\\\' AND p IN ('pro','o\\'brien')`);
    expect(ketqlValue(5)).toBe("5");
  });

  it("binds {name:Type} from the variable of the same name, whole lists included", () => {
    const ketql =
      "a = {plan:String} AND b IN {plans:Array(String)} AND c = {none:String} $" + "{plan:csv}";
    expect(declaredParams(ketql)).toEqual(["plan", "plans", "none"]);
    expect(run({ queryType: "ketql", ketql }).params).toEqual({
      plan: "pro",
      plans: ["pro", "o'brien"],
    });
  });

  it("prefers a parameter's own value, and drops empty ones", () => {
    const ketql = "{plan:String} {plans:String} {date_from}";
    const params = { plan: "team-$kind", plans: "$plans", old: " " };
    expect(run({ queryType: "ketql", ketql, params }).params).toEqual({
      plan: "team-deploy",
      plans: ["pro", "o'brien"],
    });
    expect(run({ queryType: "insight", insightId: "$plan" })).toMatchObject({
      insightId: "pro",
      params: undefined,
    });
  });

  it("takes numbers and booleans of a provisioned dashboard as text", () => {
    const params = { n: 5, on: false } as unknown as KetQuery["params"];
    expect(run({ queryType: "insight", insightId: "i", params }).params).toEqual({
      n: "5",
      on: "false",
    });
  });

  it("uses panel-scoped values and expands lists of kinds and tags", () => {
    expect(run({ ketql: "$plan" }, { plan: { value: "row" } }).ketql).toBe("row");
    expect(
      run({ queryType: "annotations", kinds: ["$kind"], tags: ["$plans", "x"] }),
    ).toMatchObject({ kinds: ["deploy"], tags: ["pro", "o'brien", "x"] });
  });
});

describe("KetDataSource", () => {
  it("sends only complete queries", () => {
    const d = ds();
    const ok = (q: Partial<KetQuery>) => d.filterQuery({ refId: "A", ...q });
    expect([ok({}), ok({ insightId: "ins_1" }), ok({ queryType: "annotations" })]).toEqual([
      false,
      true,
      true,
    ]);
    expect([
      ok({ queryType: "ketql", ketql: " " }),
      ok({ queryType: "ketql", ketql: "S" }),
    ]).toEqual([false, true]);
    expect(ok({ ...d.getDefaultQuery(), queryType: "ketql" })).toBe(true);
  });

  it("reads the schema once, and again after a failure", async () => {
    const d = ds();
    answers.schema = new Error("down");
    await expect(d.schema()).rejects.toThrow("down");
    answers.schema = {
      views: [{ name: "events", columns: [{ name: "event", type: "String" }] }],
      properties: [{ scope: "user", key: "plan", type: "String" }],
    };
    const labels = suggestions(await d.schema()).map((s) => s.label);
    await d.schema();
    expect(resources).toHaveLength(2);
    expect(labels).toEqual(
      expect.arrayContaining(["{date_from}", "events", "event", "user.properties.plan"]),
    );
  });
});

it("offers the annotation kinds Ket has", () => {
  const spec = JSON.parse(
    fs.readFileSync(path.join(root, "../../server/priv/openapi/ket.json"), "utf8"),
  );
  const params = spec.paths["/api/v1/projects/{project_id}/annotations"].get.parameters;
  const kinds = params.find((p: { name: string }) => p.name === "kinds");
  expect(ANNOTATION_KINDS).toEqual(kinds.schema.items.enum);
});

it("builds an AMD module Grafana's loader can define, and a manifest without placeholders", () => {
  const out = fs.mkdtempSync(path.join(os.tmpdir(), "ket-grafana-"));
  try {
    execFileSync("node", ["scripts/build.mjs", "--out", out, "--id", "acme-ket-datasource"], {
      cwd: root,
    });
    const provided: Record<string, unknown> = {
      react: { useState() {} },
      "@grafana/ui": {},
      "@grafana/runtime": { DataSourceWithBackend: class {} },
      "@grafana/data": {
        DataSourceVariableSupport: class {},
        DataSourcePlugin: class {
          setConfigEditor() {
            return this;
          }
          setQueryEditor() {
            return this;
          }
        },
      },
    };
    let exports: { plugin?: unknown } = {};
    const define = (names: string[], factory: (...deps: unknown[]) => typeof exports) => {
      exports = factory(...names.map((n) => provided[n]));
    };
    new Function("define", fs.readFileSync(path.join(out, "module.js"), "utf8"))(define);
    expect(exports.plugin).toBeDefined();

    const manifest = fs.readFileSync(path.join(out, "plugin.json"), "utf8");
    expect(JSON.parse(manifest)).toMatchObject({ id: "acme-ket-datasource", backend: true });
    expect(manifest).not.toContain("%");
    expect(fs.readdirSync(out)).toEqual(expect.arrayContaining(["LICENSE", "README.md", "img"]));
  } finally {
    fs.rmSync(out, { recursive: true, force: true });
  }
}, 60_000);
