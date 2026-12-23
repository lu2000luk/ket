// check-snippets (08 §4.4 #1): every ```ts / ```tsx block in docs/**/*.md type-checks with --strict. docs/plan has its
// own checker (scripts/ci/plan-types.mjs); the generated references under docs/reference/{api,mcp,scripts} are copies
// of type-checked sources and are skipped. Two programs:
//   script  blocks without imports: ambient @ket/script-types, webworker lib (the workerd script runtime);
//   app     blocks with imports or JSX: DOM lib, @ket/* resolved to the workspace sources, third-party modules
//           (motion, react-email, next, …) typed `any`, React a hook-only stub and intrinsic JSX elements permissive (UI Kit
//           TSX is Preact: @types/react's JSX would reject `class`).
// ```ts nocheck <reason> opts out; at most 5 % of the blocks may.
//   node scripts/docs/check-snippets.mjs
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import ts from "typescript";
import { rel, run } from "../ci/lib.mjs";
import { docFiles } from "./check-docs.mjs";

const GENERATED = /^docs\/reference\/(api|mcp|scripts)\//;
const NOCHECK_BUDGET = 0.05;

// @ket/* specifiers -> workspace source files (the packages' dist is not built in the docs job)
const KET_MODULES = {
  "@ket/js": "packages/sdk-js/src/index.ts",
  "@ket/js/ai": "packages/sdk-js/src/ai.ts",
  "@ket/js/in-app": "packages/sdk-js/src/in-app.ts",
  "@ket/js/feedback": "packages/sdk-js/src/feedback-widget.ts",
  "@ket/js/node": "packages/sdk-js/src/node.ts",
  "@ket/js/edge": "packages/sdk-js/src/edge.ts",
  "@ket/js/tracing": "packages/sdk-js/src/tracing.ts",
  "@ket/js/workers": "packages/sdk-js/src/edge.ts",
  "@ket/react": "packages/sdk-react/src/index.tsx",
  "@ket/next": "packages/next/src/index.ts",
  "@ket/next/client": "packages/next/src/client.tsx",
  "@ket/openfeature-web": "packages/openfeature-web/src/index.ts",
  "@ket/openfeature-server": "packages/openfeature-server/src/index.ts",
  "@ket/otel": "packages/otel/src/index.ts",
  "@ket/script-test": "packages/script-test/src/index.ts",
  "@ket/ui/dsr": "packages/ui/src/dsr/index.ts",
  "@ket/ui/dsr/react": "packages/ui/src/dsr/react.tsx",
  "@ket/ui-kit": "server/priv/ui_kit/ket-ui-kit/index.d.ts",
  "@ket/ui-kit/email": "server/priv/ui_kit/ket-ui-kit/email.d.ts",
  "@ket/ui-kit/kit": "server/priv/ui_kit/ket-ui-kit/kit.d.ts",
};

// a module file mapped by `paths`, so the SDK sources that import "react" see it too instead of @types/react
const REACT_STUB = `export type ReactNode = any;
export type ComponentType<P = {}> = (props: P) => any;
export declare function useState<T>(initial: T | (() => T)): [T, (next: T | ((prev: T) => T)) => void];
export declare function useRef<T>(initial: T | null): { current: T | null };
export declare function useEffect(effect: () => void | (() => void), deps?: readonly unknown[]): void;
export declare function useLayoutEffect(effect: () => void | (() => void), deps?: readonly unknown[]): void;
export declare function useMemo<T>(factory: () => T, deps: readonly unknown[]): T;
export declare function useCallback<T extends (...args: any[]) => any>(fn: T, deps: readonly unknown[]): T;
declare const React: any;
export default React;
`;

const APP_STUBS = `declare module "react-dom";
declare module "react-dom/client";
declare module "preact";
declare module "preact/hooks";
declare module "motion";
declare module "motion/react";
declare module "react-email";
declare module "@react-email/components";
declare module "next/headers";
declare module "next/server";
declare module "@openfeature/web-sdk";
declare module "@openfeature/server-sdk";
declare module "node:test";
declare namespace JSX {
  type Element = any;
  interface IntrinsicElements { [name: string]: any }
  interface ElementChildrenAttribute { children: {} }
}
`;

/** ts/tsx fenced blocks of one markdown file (indented fences too): { lang, nocheck, body, line }. */
export function blocks(text) {
  const out = [];
  let cur = null;
  text.split(/\r?\n/).forEach((l, i) => {
    const m = /^(\s*)(`{3,})(.*)$/.exec(l);
    if (!cur && m) {
      const [lang, flag] = m[3].trim().split(/\s+/);
      cur = {
        indent: m[1].length,
        fence: m[2],
        lang,
        nocheck: flag === "nocheck",
        body: [],
        line: i + 2,
      };
    } else if (cur && m && m[2].length >= cur.fence.length && !m[3].trim()) {
      if (cur.lang === "ts" || cur.lang === "tsx")
        out.push({
          lang: cur.lang,
          nocheck: cur.nocheck,
          body: cur.body.join("\n"),
          line: cur.line,
        });
      cur = null;
    } else if (cur) cur.body.push(l.slice(Math.min(cur.indent, /^\s*/.exec(l)[0].length)));
  });
  return out;
}

// a UI Kit email template starts with a front matter block; keep the line count so positions still match
const stripFrontMatter = (body) =>
  body.replace(/^---\n[\s\S]*?\n---\n/, (fm) => "\n".repeat(fm.split("\n").length - 1));

const isApp = (b) =>
  b.lang === "tsx" ||
  [
    ...b.body.matchAll(
      /^\s*(?:import|export)\b[^;]*?from\s+["']([^"']+)["']|^\s*import\s+["']([^"']+)["']/gm,
    ),
  ].some((m) => (m[1] ?? m[2]) !== "@ket/script-types");

export function checkSnippets(
  root,
  files = docFiles(root).filter((f) => !GENERATED.test(rel(root, f))),
) {
  const errors = [];
  const tmp = mkdtempSync(join(tmpdir(), "docs-snippets-"));
  const origin = new Map(); // temp file -> { doc, line }
  const groups = { script: [], app: [] };
  let total = 0;
  const skipped = [];
  try {
    let n = 0;
    for (const doc of files) {
      for (const b of blocks(readFileSync(doc, "utf8"))) {
        total++;
        if (b.nocheck) {
          skipped.push(`${rel(root, doc)}:${b.line}`);
          continue;
        }
        const kind = isApp(b) ? "app" : "script";
        const f = join(tmp, `block${n++}.${b.lang}`);
        writeFileSync(f, `${stripFrontMatter(b.body)}\nexport {};\n`); // module scope: blocks share no names
        origin.set(resolve(f), { doc: rel(root, doc), line: b.line });
        groups[kind].push(f);
      }
    }
    if (total && skipped.length / total > NOCHECK_BUDGET)
      errors.push(
        `${skipped.length} of ${total} ts/tsx blocks are nocheck (budget ${NOCHECK_BUDGET * 100} %): ${skipped.join(", ")}`,
      );
    const base = {
      strict: true,
      noEmit: true,
      target: ts.ScriptTarget.ES2023,
      module: ts.ModuleKind.ESNext,
      moduleResolution: ts.ModuleResolutionKind.Bundler,
      types: [],
      skipLibCheck: true,
    };
    const programs = [];
    if (groups.script.length)
      programs.push(
        ts.createProgram([join(root, "packages/script-types/index.d.ts"), ...groups.script], {
          ...base,
          lib: ["lib.es2023.d.ts", "lib.webworker.d.ts"],
        }),
      );
    if (groups.app.length) {
      const stubs = join(tmp, "stubs.d.ts");
      const react = join(tmp, "react.d.ts");
      writeFileSync(stubs, APP_STUBS);
      writeFileSync(react, REACT_STUB);
      programs.push(
        ts.createProgram([stubs, ...groups.app], {
          ...base,
          lib: ["lib.es2023.d.ts", "lib.dom.d.ts", "lib.dom.iterable.d.ts"],
          jsx: ts.JsxEmit.Preserve,
          allowImportingTsExtensions: true,
          paths: {
            ...Object.fromEntries(
              Object.entries(KET_MODULES).map(([k, v]) => [k, [join(root, v)]]),
            ),
            react: [react],
          },
        }),
      );
    }
    for (const program of programs)
      for (const sf of program.getSourceFiles()) {
        const o = origin.get(resolve(sf.fileName));
        if (!o) continue; // the packages' own sources are checked by their own typecheck
        for (const d of ts.getPreEmitDiagnostics(program, sf)) {
          const msg = ts.flattenDiagnosticMessageText(d.messageText, " ");
          errors.push(
            `${o.doc}:${o.line + sf.getLineAndCharacterOfPosition(d.start ?? 0).line}: TS${d.code} ${msg}`,
          );
        }
      }
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
  return errors;
}

if (process.argv[1] === fileURLToPath(import.meta.url))
  run("check-snippets", checkSnippets(resolve(fileURLToPath(new URL("../../", import.meta.url)))));
