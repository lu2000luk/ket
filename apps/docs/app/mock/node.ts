// Engine inputs in Node (check:mock and the tests): from a built `.data/<version>/mock/` directory (the shipped
// standalone validators), or straight from `buildMock` output with Ajv compiling at run time.
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { type Mock, makeAjv } from "./build.ts";
import type { EngineDeps } from "./engine.ts";
import type { McpDeps } from "./mcp.ts";
import type { MockIndex, MockTag, Obj, Validate } from "./types.ts";

type Deps = Pick<EngineDeps, "index" | "tag" | "validators"> & Pick<McpDeps, "toolset">;

export function fromDir(dir: string): Deps {
  const read = (p: string) => JSON.parse(readFileSync(join(dir, p), "utf8"));
  return {
    index: read("index.json") as MockIndex,
    tag: async (t) => read(`spec/${t}.json`) as MockTag,
    validators: async (m) =>
      (await import(pathToFileURL(join(dir, "validators", `${m}.js`)).href)).validators as Record<
        string,
        Validate
      >,
    toolset: async (s) => read(`mcp/${s}.json`) as Obj[],
  };
}

export function fromMock(mock: Mock): Deps {
  const compiled = new Map<string, Record<string, Validate>>();
  return {
    index: mock.index,
    tag: async (t) => {
      const tag = mock.tags[t];
      for (const id of Object.keys(tag.ops)) tag.validators[id] ??= tag.tag;
      return tag;
    },
    // module names are the tag (or `<tag>.<n>`): compile the whole tag once
    validators: async (m) => {
      const tag = mock.tags[m.replace(/\.\d+$/, "")];
      let v = compiled.get(tag.tag);
      if (!v) {
        const ajv = makeAjv(tag.schemas, false);
        v = Object.fromEntries(
          Object.values(tag.ops).map((op) => [op.id, ajv.compile(op.input) as Validate]),
        );
        compiled.set(tag.tag, v);
      }
      return v;
    },
    toolset: async (s) => mock.toolsets[s] ?? [],
  };
}
