// Reference page kinds (30 §6.3, #601): the generated markdown of an Op, an MCP toolset, the hook list and the webhook
// events is replaced (or extended) at build time by HTML built from the reference data of 30 §5.2 — badges, field
// lists with nested objects, enums, constraints and defaults, error tables and examples. The markdown stays the
// page's twin and what GitHub shows; env vars and `bill.toml` render from their generated markdown tables.
import { existsSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { toHtml } from "hast-util-to-html";
import { sitePath } from "../base.ts";
import { ICONS, TRYIT_OPEN } from "./icons.ts";
import { type RenderEnv, renderMarkdown } from "./markdown.ts";
import { later } from "./sections.ts";
import type { TocItem } from "./types.ts";

type Obj = Record<string, unknown>;
const isObj = (v: unknown): v is Obj => typeof v === "object" && v !== null && !Array.isArray(v);
const obj = (v: unknown): Obj => (isObj(v) ? v : {});
const arr = (v: unknown): unknown[] => (Array.isArray(v) ? v : []);
const str = (v: unknown): string => (typeof v === "string" ? v : "");

export interface OpEntry {
  id: string;
  tag: string;
  method: string;
  path: string;
  op: Obj;
}

export interface RefData {
  /** components.schemas of ket.json */
  schemas: Obj;
  ops: Map<string, OpEntry>;
  /** MCP tool by name and by Op */
  tools: Map<string, Obj>;
  toolOf: Map<string, Obj>;
  hooks: Obj[];
  /** script-api.json */
  script: Obj;
  webhooks: Obj | null;
  errors: Map<string, { status: number; meaning: string }>;
  /** config.json vars, in env-vars.md order */
  config: Obj[];
  /** bill.json (bill keys for search) */
  bill?: Obj | null;
}

const readJson = (file: string): Obj | null =>
  existsSync(file) ? obj(JSON.parse(readFileSync(file, "utf8"))) : null;

/** The reference data from the committed files (any may be missing: its page kinds then render as markdown). */
export function loadReference(
  openapiFile: string | null,
  dataDir: string,
  hooksFile: string | null,
) {
  const spec = openapiFile ? readJson(openapiFile) : null;
  const ops = new Map<string, OpEntry>();
  for (const [path, item] of Object.entries(obj(spec?.paths)))
    for (const [method, raw] of Object.entries(obj(item))) {
      const op = obj(raw);
      const id = str(op.operationId);
      if (id)
        ops.set(id, { id, tag: str(arr(op.tags)[0]), method: method.toUpperCase(), path, op });
    }
  const mcp = readJson(join(dataDir, "mcp.json"));
  const tools = new Map<string, Obj>();
  const toolOf = new Map<string, Obj>();
  for (const t of arr(mcp?.tools).map(obj)) {
    tools.set(str(t.name), t);
    toolOf.set(str(obj(t._meta)["io.ket/op"]), t);
  }
  const errors = new Map<string, { status: number; meaning: string }>();
  for (const e of arr(readJson(join(dataDir, "errors.json"))?.errors).map(obj))
    errors.set(str(e.code), { status: Number(e.status), meaning: str(e.meaning) });
  return {
    schemas: obj(obj(spec?.components).schemas),
    ops,
    tools,
    toolOf,
    hooks: arr((hooksFile ? readJson(hooksFile) : null)?.families).map(obj),
    script: readJson(join(dataDir, "script-api.json")) ?? {},
    webhooks: readJson(join(dataDir, "webhook-events.json")),
    errors,
    config: arr(readJson(join(dataDir, "config.json"))?.vars).map(obj),
    bill: readJson(join(dataDir, "bill.json")),
  } satisfies RefData;
}

export type RefKind = "op" | "toolset" | "hooks" | "webhooks" | "scripts" | "env" | "bill";

/** The page kind of `docs/<file>`, or null for prose (and the generated indexes). */
export function refKind(file: string): RefKind | null {
  if (/^reference\/api\/[^/]+\/(?!README\.md$)[^/]+\.md$/.test(file)) return "op";
  if (/^reference\/mcp\/(?!README\.md$)[^/]+\.md$/.test(file)) return "toolset";
  if (file === "reference/hooks.md") return "hooks";
  if (file === "reference/webhook-events.md") return "webhooks";
  if (file === "reference/scripts/globals.md") return "scripts";
  if (file === "reference/env-vars.md") return "env";
  if (file === "reference/bill-toml.md") return "bill";
  return null;
}

// -- small HTML helpers ---------------------------------------------------------------------------------------------

export const esc = (s: string) =>
  s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;");

/** Pointers into docs/plan, which the site does not publish: `(01 §13)`, `(plan 11 §12.4)`, `(OD-61, 04 §3.6)`. */
export const stripPlanRefs = (s: string) =>
  s.replace(/\s*\((?:plan:? )?(?:\d\d §|OD-\d|R-\d|ADR-\d)[^)]*\)/g, "");

/** One-paragraph descriptions (field docs): `code`, **bold** and line breaks; everything else is text. */
export function inline(md: string): string {
  return esc(stripPlanRefs(md).trim())
    .replace(/`([^`]+)`/g, "<code>$1</code>")
    .replace(/\*\*([^*]+)\*\*/g, "<strong>$1</strong>")
    .replace(/\s*\n\s*/g, " ");
}

const chip = (label: string, value: string, href?: string) => {
  const inner = `${label ? `<span class="chip-label">${esc(label)}</span>` : ""}<span class="chip-value">${esc(value)}</span>`;
  return href
    ? `<a class="chip" href="${esc(href)}">${inner}</a>`
    : `<span class="chip">${inner}</span>`;
};

const heading = (tag: "h2" | "h3", id: string, html: string, toc: TocItem[], text: string) => {
  toc.push({ id, title: text, depth: tag === "h2" ? 2 : 3 });
  return `<${tag} id="${esc(id)}"><a href="#${esc(id)}" class="heading-link">${html}</a></${tag}>`;
};

/** A code figure like the markdown's (copy button, label); `tabs` makes a tab group of several. */
function code(
  env: RenderEnv,
  blocks: { label: string; lang: string; source: string }[],
  group: string,
) {
  const pre = (b: { lang: string; source: string }) =>
    toHtml(env.highlighter.pre(b.source, b.lang, new Set()) as never);
  const copy = `<button type="button" class="code-copy" aria-label="Copy code" data-copy="">${ICONS.copy}${ICONS.check}</button>`;
  if (blocks.length === 1) {
    const [b] = blocks;
    return `<figure class="code" data-lang="${esc(b.lang)}"><figcaption><span class="code-label">${esc(b.label)}</span>${copy}</figcaption>${pre(b)}</figure>`;
  }
  const tabs = blocks
    .map(
      (b, i) =>
        `<button type="button" role="tab" id="tab-${group}-${i}" aria-selected="${i === 0}" aria-controls="tabpanel-${group}-${i}" tabindex="${i === 0 ? 0 : -1}">${esc(b.label)}</button>`,
    )
    .join("");
  const panels = blocks
    .map(
      (b, i) =>
        `<div role="tabpanel" id="tabpanel-${group}-${i}" aria-labelledby="tab-${group}-${i}"${i ? " hidden" : ""}>${pre(b)}</div>`,
    )
    .join("");
  return `<figure class="code code-tabs" data-tabs=""><figcaption><div role="tablist" class="code-tablist">${tabs}</div>${copy}</figcaption>${panels}</figure>`;
}

const json = (v: unknown) => JSON.stringify(v, null, 2);

// -- field lists ----------------------------------------------------------------------------------------------------

interface FieldCtx {
  /** resolves a `$ref` (OpenAPI components or none) */
  resolve: (s: Obj) => Obj;
  seen: Set<string>;
  depth: number;
}

const refName = (s: Obj) => /\/([^/]+)$/.exec(str(s.$ref))?.[1] ?? "";

/** A schema's type as shown next to a field name. */
export function typeLabel(s0: Obj, ctx: FieldCtx): string {
  const s = ctx.resolve(s0);
  const ref = refName(s0);
  const nullable = s.nullable === true ? " | null" : "";
  if (Array.isArray(s.type)) {
    const types = (s.type as unknown[]).map(String);
    const base = types.filter((t) => t !== "null");
    const one = base.length === 1 ? typeLabel({ ...s, type: base[0] }, ctx) : base.join(" | ");
    return types.includes("null") ? `${one} | null` : one;
  }
  for (const k of ["oneOf", "anyOf"] as const)
    if (Array.isArray(s[k]))
      return arr(s[k])
        .map((x) => typeLabel(obj(x), ctx))
        .join(" | ");
  if (s.type === "array") return `${typeLabel(obj(s.items), ctx)}[]${nullable}`;
  if (ref && (s.type === "object" || s.properties)) return ref + nullable;
  const t = str(s.type) || (s.properties ? "object" : "any");
  return (s.format ? `${t}<${str(s.format)}>` : t) + nullable;
}

/** The properties a schema's children come from: an object's, an array's items', allOf merged. */
function childProps(s0: Obj, ctx: FieldCtx): { props: Obj; required: string[] } | null {
  let s = ctx.resolve(s0);
  if (s.type === "array" || (Array.isArray(s.type) && s.items)) s = ctx.resolve(obj(s.items));
  if (Array.isArray(s.allOf)) {
    const merged = { props: {} as Obj, required: [] as string[] };
    for (const part of arr(s.allOf)) {
      const c = childProps(obj(part), ctx);
      if (c) {
        Object.assign(merged.props, c.props);
        merged.required.push(...c.required);
      }
    }
    return Object.keys(merged.props).length ? merged : null;
  }
  const props = obj(s.properties);
  if (!Object.keys(props).length) return null;
  return { props, required: arr(s.required).map(String) };
}

function constraints(s: Obj): string[] {
  const out: string[] = [];
  const n = (k: string, label: string) => {
    if (typeof s[k] === "number") out.push(`${label} ${s[k]}`);
  };
  n("minimum", "≥");
  n("maximum", "≤");
  n("exclusiveMinimum", ">");
  n("exclusiveMaximum", "<");
  n("minLength", "min length");
  n("maxLength", "max length");
  n("minItems", "min items");
  n("maxItems", "max items");
  if (typeof s.pattern === "string") out.push(`pattern ${s.pattern}`);
  return out;
}

function field(name: string, s0: Obj, required: boolean, id: string, ctx: FieldCtx): string {
  const s = ctx.resolve(s0);
  const items = s.type === "array" ? ctx.resolve(obj(s.items)) : null;
  const desc = str(s0.description) || str(s.description);
  const enumVals = arr(s.enum ?? items?.enum);
  const meta: string[] = [];
  if (s.default !== undefined) meta.push(`Default <code>${esc(JSON.stringify(s.default))}</code>`);
  for (const c of constraints(s)) meta.push(esc(c));
  if (s.deprecated === true) meta.push('<span class="field-deprecated">deprecated</span>');
  const chips = enumVals.length
    ? `<div class="field-enum">${enumVals.map((v) => `<code>${esc(typeof v === "string" ? v : JSON.stringify(v))}</code>`).join("")}</div>`
    : "";
  const ref = str(s0.$ref) || str(obj(s.items).$ref);
  const kids = ctx.depth < 6 && !(ref && ctx.seen.has(ref)) ? childProps(s0, ctx) : null;
  let nested = "";
  if (kids) {
    const sub: FieldCtx = {
      ...ctx,
      depth: ctx.depth + 1,
      seen: ref ? new Set([...ctx.seen, ref]) : ctx.seen,
    };
    const prefix = items ? `${id}[]` : id;
    const count = Object.keys(kids.props).length;
    nested = `<details class="field-children"><summary>${count} ${count === 1 ? "field" : "fields"}</summary>${fieldList(kids.props, kids.required, prefix, sub)}</details>`;
  }
  return `<div class="field" id="${esc(id)}"><div class="field-head"><a class="field-name" href="#${esc(id)}">${esc(name)}</a><span class="field-type">${esc(typeLabel(s0, ctx))}</span>${required ? '<span class="field-required">required</span>' : ""}</div>${desc ? `<div class="field-desc">${inline(desc)}</div>` : ""}${meta.length ? `<div class="field-meta">${meta.join(" · ")}</div>` : ""}${chips}${nested}</div>`;
}

/** A list of fields; ids are `<prefix>.<name>` (deep links, 30 §15.6). */
export function fieldList(props: Obj, required: string[], prefix: string, ctx: FieldCtx): string {
  const names = Object.keys(props).sort(
    (a, b) => Number(required.includes(b)) - Number(required.includes(a)) || a.localeCompare(b),
  );
  return `<div class="fields">${names.map((n) => field(n, obj(props[n]), required.includes(n), `${prefix}.${n}`, ctx)).join("")}</div>`;
}

const ctxFor = (schemas: Obj): FieldCtx => ({
  resolve: (s) => {
    const name = refName(s);
    return name && isObj(schemas[name]) ? { ...(schemas[name] as Obj), ...s, $ref: undefined } : s;
  },
  seen: new Set(),
  depth: 0,
});

// -- page kinds -----------------------------------------------------------------------------------------------------

export interface RefPage {
  html: string;
  toc: TocItem[];
  anchors: string[];
}

const anchorsOf = (html: string) =>
  [...html.matchAll(/ id="([^"]+)"/g)].map((m) => m[1].toLowerCase());

/** The rich HTML of a reference page, or null when its data is missing (the markdown then stands). */
export async function renderReference(
  kind: RefKind,
  file: string,
  markdown: string,
  data: RefData,
  env: RenderEnv,
): Promise<RefPage | null> {
  const out =
    kind === "op"
      ? await opPage(file, data, env)
      : kind === "toolset"
        ? toolsetPage(file, markdown, data, env)
        : kind === "hooks"
          ? await hooksPage(file, markdown, data, env)
          : kind === "scripts"
            ? await scriptsPage(file, markdown, data, env)
            : kind === "env"
              ? await envPage(file, markdown, data, env)
              : kind === "webhooks"
                ? await webhooksPage(file, markdown, data, env)
                : await panelPage(kind, file, markdown, env);
  return out && { ...out, anchors: anchorsOf(out.html) };
}

/** The site URL of `docs/<to>` (a site path, with an optional hash). */
function href(env: RenderEnv, to: string): string {
  const [path, hash] = to.split("#");
  return sitePath(env.base, path) + (hash ? `#${hash}` : "");
}

const permAnchor = (p: string) => p.replace(":", "-");

async function opPage(file: string, data: RefData, env: RenderEnv) {
  const id = file.replace(/^.*\//, "").replace(/\.md$/, "");
  const entry = data.ops.get(id);
  if (!entry) return null;
  const o = entry.op;
  const ctx = ctxFor(data.schemas);
  const toc: TocItem[] = [];
  const parts: string[] = [];
  parts.push(`<h1>${esc(id)}</h1>`);
  if (o.summary) parts.push(`<p class="ref-lead">${inline(str(o.summary))}</p>`);
  parts.push(
    `<div class="endpoint"><span class="method method-${entry.method.toLowerCase()}">${entry.method}</span><code>${esc(entry.path)}</code></div>`,
  );
  const tool = data.toolOf.get(id);
  const chips: string[] = [];
  const perm = str(o["x-ket-permission"]);
  if (perm)
    chips.push(chip("Permission", perm, href(env, `reference/permissions#${permAnchor(perm)}`)));
  if (o["x-ket-scope"]) chips.push(chip("Scope", str(o["x-ket-scope"])));
  if (o["x-ket-risk"]) chips.push(chip("Risk", str(o["x-ket-risk"])));
  const confirm = str(o["x-ket-confirm"]);
  if (confirm && confirm !== "never") chips.push(chip("Confirm", confirm));
  if (o["x-ket-idempotent"]) chips.push(chip("", "idempotent"));
  if (o["x-ket-dry-run"]) chips.push(chip("", "dry run"));
  if (o["x-ket-page"]) chips.push(chip("", "paged"));
  if (o["x-ket-long-running"]) chips.push(chip("", "long-running"));
  if (o["x-ket-approval"]) chips.push(chip("", "approval gate"));
  if (o["x-ket-secret-output"]) chips.push(chip("", "secret shown once"));
  if (o.deprecated)
    chips.push('<span class="chip chip-warn"><span class="chip-value">deprecated</span></span>');
  if (tool) {
    const set = str(obj(tool._meta)["io.ket/toolset"]);
    chips.push(chip("MCP", str(tool.name), href(env, `reference/mcp/${set}#${str(tool.name)}`)));
  }
  if (chips.length) parts.push(`<div class="chips">${chips.join("")}</div>`);
  const description = str(o.description).trim();
  if (description) {
    const r = await renderMarkdown(file, description, env);
    parts.push(r.html);
  }
  const head = parts.length;

  // request: path and query parameters, then the JSON body
  const params = arr(o.parameters).map(obj);
  const section = (where: string) => {
    const ps = params.filter((p) => p.in === where);
    if (!ps.length) return "";
    const props: Obj = {};
    const req: string[] = [];
    for (const p of ps) {
      props[str(p.name)] = {
        ...obj(p.schema),
        description: str(p.description) || str(obj(p.schema).description),
      };
      if (p.required) req.push(str(p.name));
    }
    return fieldList(props, req, where, ctx);
  };
  const path = section("path");
  const query = section("query");
  const bodySchema = obj(obj(obj(obj(o.requestBody).content)["application/json"]).schema);
  const body = childProps(bodySchema, ctx);
  const otherBody = Object.keys(obj(obj(o.requestBody).content)).filter(
    (t) => t !== "application/json",
  );
  if (path || query || body || otherBody.length) {
    parts.push(heading("h2", "parameters", "Parameters", toc, "Parameters"));
    if (path) parts.push(heading("h3", "path-parameters", "Path", toc, "Path"), path);
    if (query) parts.push(heading("h3", "query-parameters", "Query", toc, "Query"), query);
    if (body)
      parts.push(
        heading("h3", "body", "Body", toc, "Body"),
        fieldList(body.props, body.required, "body", ctx),
      );
    else if (otherBody.length)
      parts.push(
        heading("h3", "body", "Body", toc, "Body"),
        `<p>${otherBody.map((t) => `<code>${esc(t)}</code>`).join(", ")}</p>`,
      );
  }

  const ok = obj(obj(o.responses)["200"] ?? obj(o.responses)["201"]);
  const okJson = obj(obj(ok.content)["application/json"]);
  const respSchema = obj(okJson.schema);
  const resp = childProps(respSchema, ctx);
  if (resp || Object.keys(respSchema).length) {
    parts.push(heading("h2", "response", "Response", toc, "Response"));
    parts.push(
      resp
        ? later(fieldList(resp.props, resp.required, "response", ctx))
        : `<p>${esc(typeLabel(respSchema, ctx))}</p>`,
    );
  }

  const codes = arr(o["x-ket-errors"]).map(String);
  if (codes.length) {
    parts.push(heading("h2", "errors", "Errors", toc, "Errors"));
    const rows = codes
      .map((c) => {
        const e = data.errors.get(c);
        return `<tr><td><a href="${esc(href(env, `reference/errors#${c}`))}"><code>${esc(c)}</code></a></td><td>${e ? e.status : ""}</td><td>${e ? inline(e.meaning) : ""}</td></tr>`;
      })
      .join("");
    parts.push(
      `<div class="table-wrap"><table><thead><tr><th>Code</th><th>HTTP</th><th>Meaning</th></tr></thead><tbody>${rows}</tbody></table></div>`,
    );
  }

  const examples = arr(o["x-ket-examples"]).map(obj);
  const responses = Object.values(obj(okJson.examples)).map(obj);
  if (examples.length || responses.length) {
    const title = examples.length > 1 ? "Examples" : "Example";
    parts.push(heading("h2", "example", title, toc, title));
    const body: string[] = [];
    examples.forEach((ex, i) => {
      if (ex.note) body.push(`<p class="example-note">${inline(str(ex.note))}</p>`);
      const input = obj(ex.input);
      body.push(
        code(
          env,
          [
            { label: "Input", lang: "json", source: json(input) },
            { label: "cURL", lang: "bash", source: curl(entry, input) },
          ],
          `${id}-ex${i}`.replace(/[^\w-]/g, "_"),
        ),
      );
      const r = responses[i];
      if (r && "value" in r) {
        const text = json(r.value);
        if (text.length <= 8000)
          body.push(code(env, [{ label: "Response", lang: "json", source: text }], `${id}-r${i}`));
      }
    });
    parts.push(later(body.join("\n")));
  }
  const html =
    parts.slice(0, head).join("\n") + split(tryitBox(` data-op="${esc(id)}"`), parts.slice(head));
  return { html, toc };
}

/** The env vars page with the `.env` validator after its intro, and the `bill.toml` page with the bill validator
 * after its example (30 §8.8); both are otherwise their generated markdown. */
async function panelPage(kind: "env" | "bill", file: string, markdown: string, env: RenderEnv) {
  const r = await renderMarkdown(file, markdown, env);
  const toml = r.html.indexOf('data-lang="toml"');
  const at =
    kind === "env"
      ? r.html.indexOf("<h2")
      : toml < 0
        ? -1
        : r.html.indexOf("</figure>", toml) + "</figure>".length;
  const box = tryitBox(kind === "env" ? ' data-env=""' : ' data-bill=""');
  const html = at > 0 ? `${r.html.slice(0, at)}${box}\n${r.html.slice(at)}` : r.html + box;
  return { html, toc: r.toc };
}

/** A try-it panel's slot (30 §8.4): the opener; the panel mounts here on click (components/article.tsx). */
const tryitBox = (attrs: string) =>
  `<div class="tryit" data-feature="try-it" data-tryit=""${attrs}>${TRYIT_OPEN}</div>`;

/** Reference layout (30 §7): the fields in the main column, the try-it panel beside them (sticky) on wide screens
 * and above them on narrow ones. */
const split = (aside: string, main: string[]) =>
  `\n<div class="ref-split"><aside class="ref-aside" aria-label="Try it">${aside}</aside><div class="ref-main">\n${main.join("\n")}\n</div></div>`;

/** An Op example input as a cURL call against `$KET_URL` (path params substituted, GET/DELETE as query). */
export function curl(entry: OpEntry, input: Obj): string {
  const rest: Obj = { ...input };
  const path = entry.path.replace(/\{(\w+)\}/g, (_, k: string) => {
    const v = rest[k];
    delete rest[k];
    return v === undefined ? `{${k}}` : encodeURIComponent(String(v));
  });
  const lines = [`curl -X ${entry.method} "$KET_URL${path}`];
  const asQuery = entry.method === "GET" || entry.method === "DELETE";
  if (asQuery) {
    const q = Object.entries(rest)
      .filter(([, v]) => v !== null && typeof v !== "object")
      .map(([k, v]) => `${encodeURIComponent(k)}=${encodeURIComponent(String(v))}`)
      .join("&");
    lines[0] += `${q ? `?${q}` : ""}" \\`;
  } else lines[0] += '" \\';
  lines.push('  -H "authorization: Bearer $KET_TOKEN"');
  if (!asQuery && Object.keys(rest).length) {
    lines[1] += " \\";
    lines.push('  -H "content-type: application/json" \\');
    lines.push(`  -d '${JSON.stringify(rest).replace(/'/g, "'\\''")}'`);
  }
  return lines.join("\n");
}

function toolsetPage(file: string, markdown: string, data: RefData, env: RenderEnv) {
  const set = file.replace(/^.*\//, "").replace(/\.md$/, "");
  const tools = [...data.tools.values()].filter((t) => obj(t._meta)["io.ket/toolset"] === set);
  if (!tools.length) return null;
  const title = /^# (.+)$/m.exec(markdown)?.[1].replace(/`/g, "") ?? set;
  const ctx = ctxFor({});
  const toc: TocItem[] = [];
  const parts = [`<h1>${esc(title)}</h1>`];
  tools.forEach((t, i) => {
    const name = str(t.name);
    const meta = obj(t._meta);
    const a = obj(t.annotations);
    const op = str(meta["io.ket/op"]);
    const entry = data.ops.get(op);
    parts.push(heading("h2", name, `<code>${esc(name)}</code>`, toc, name));
    if (t.title) parts.push(`<p class="ref-lead">${inline(str(t.title))}</p>`);
    const body: string[] = [];
    const chips = [
      chip(
        "Permission",
        str(meta["io.ket/permission"]),
        href(env, `reference/permissions#${permAnchor(str(meta["io.ket/permission"]))}`),
      ),
      chip("Risk", str(meta["io.ket/risk"])),
    ];
    if (a.readOnlyHint) chips.push(chip("", "read-only"));
    if (a.destructiveHint) chips.push(chip("", "destructive"));
    if (a.idempotentHint) chips.push(chip("", "idempotent"));
    if (a.openWorldHint) chips.push(chip("", "open world"));
    if (meta["io.ket/core"]) chips.push(chip("", "core"));
    if (entry)
      chips.push(
        chip(
          "REST",
          `${entry.method} ${entry.path}`,
          href(env, `reference/api/${entry.tag}/${op}`),
        ),
      );
    body.push(`<div class="chips">${chips.join("")}</div>`);
    const input = obj(t.inputSchema);
    const props = obj(input.properties);
    if (Object.keys(props).length)
      body.push(fieldList(props, arr(input.required).map(String), `${name}.arguments`, ctx));
    const ex = obj(arr(entry?.op["x-ket-examples"])[0]);
    if (ex.input)
      body.push(
        code(
          env,
          [{ label: "tools/call", lang: "json", source: json({ name, arguments: ex.input }) }],
          `${set}-${i}`,
        ),
      );
    parts.push(later(body.join("\n")));
  });
  const html = parts[0] + split(tryitBox(` data-toolset="${esc(set)}"`), parts.slice(1));
  return { html, toc };
}

/** The ctx members of a hook's context type, its own first, then each inherited interface's. */
function ctxFields(type: string, script: Obj): { own: Obj; inherited: [string, Obj][] } | null {
  const ifaces = obj(script.interfaces);
  const props = (name: string): Obj => {
    const out: Obj = {};
    for (const m of arr(obj(ifaces[name]).members).map(obj))
      out[str(m.name)] = {
        type: str(m.type) || str(m.kind),
        description: str(m.doc),
        optional: m.optional,
      };
    return out;
  };
  if (!ifaces[type]) return null;
  const inherited: [string, Obj][] = [];
  const walk = (name: string, seen: Set<string>) => {
    for (const p of arr(obj(ifaces[name]).extends).map(String)) {
      const base = p.replace(/<.*$/, "");
      if (seen.has(base) || !ifaces[base]) continue;
      seen.add(base);
      inherited.push([base, props(base)]);
      walk(base, seen);
    }
  };
  walk(type, new Set([type]));
  return { own: props(type), inherited };
}

/** TS member list as fields: the type text is shown verbatim. */
function tsFields(props: Obj, prefix: string): string {
  const names = Object.keys(props);
  return `<div class="fields">${names
    .map((n) => {
      const p = obj(props[n]);
      const id = `${prefix}.${n}`;
      return `<div class="field" id="${esc(id)}"><div class="field-head"><a class="field-name" href="#${esc(id)}">${esc(n)}${p.optional ? "?" : ""}</a><span class="field-type">${esc(str(p.type))}</span></div>${p.description ? `<div class="field-desc">${inline(str(p.description))}</div>` : ""}</div>`;
    })
    .join("")}</div>`;
}

const ms = (v: unknown) => {
  const n = Number(v);
  if (!Number.isFinite(n) || v === null) return "";
  return n >= 60_000 ? `${n / 60_000} min` : n >= 1000 ? `${n / 1000} s` : `${n} ms`;
};

/** A hook family's example: its first use in the owner examples or docs, else the assignment it registers. */
export function hookExample(f: Obj, script: Obj): { code: string; source: string | null } {
  const found = obj(obj(script.hooks)[str(f.id)]);
  if (found.code) return { code: str(found.code), source: str(found.source) };
  const api = str(f.api).replace(
    /\(([^)]*)\)/g,
    (_, args: string) =>
      `(${args
        .split(",")
        .map((a) => a.trim())
        .filter(Boolean)
        .map((a) => `"${a}"`)
        .join(", ")})`,
  );
  return {
    code: `${api} = async (ctx) => {\n  // ctx: Ket.${str(f.ctx_schema)}\n};`,
    source: null,
  };
}

async function hooksPage(file: string, markdown: string, data: RefData, env: RenderEnv) {
  if (!data.hooks.length) return null;
  // the markdown's summary table is replaced by one section per hook below
  const r = await renderMarkdown(file, markdown.replace(/^\|.*\n?/gm, ""), env);
  const toc: TocItem[] = [...r.toc];
  const parts = [r.html, heading("h2", "hooks", "Hooks", toc, "Hooks")];
  data.hooks.forEach((f, i) => {
    const id = str(f.id);
    const sync = obj(f.sync);
    parts.push(heading("h3", id, `<code>${esc(id)}</code>`, toc, id));
    if (f.fires) parts.push(`<p class="ref-lead">${inline(`Fires ${str(f.fires)}.`)}</p>`);
    const body: string[] = [];
    // the API path only when it says more than the heading (`jobs.job(name).run`)
    const chips = str(f.api) === id ? [] : [chip("API", str(f.api))];
    chips.push(chip("Call site", str(f.call_site)));
    const t = ms(sync.default_timeout_ms);
    if (t) chips.push(chip("Timeout", `${t} / ${ms(sync.max_timeout_ms)}`));
    if (sync.fail_mode) chips.push(chip("On error", str(sync.fail_mode)));
    chips.push(
      chip(
        "",
        f.always_durable ? "always durable" : f.no_background ? "sync only" : "sync + .background",
      ),
    );
    if (f.keyed) chips.push(chip("", "keyed"));
    if (f.tier) chips.push(chip("Tier", str(f.tier)));
    body.push(`<div class="chips">${chips.join("")}</div>`);
    const fields = ctxFields(str(f.ctx_schema), data.script);
    if (fields) {
      body.push(`<p class="ref-sub">Context <code>Ket.${esc(str(f.ctx_schema))}</code></p>`);
      body.push(tsFields(fields.own, `${id}.ctx`));
      for (const [base, props] of fields.inherited)
        if (Object.keys(props).length)
          body.push(
            `<details class="field-children"><summary>${Object.keys(props).length} from <code>${esc(base)}</code></summary>${tsFields(props, `${id}.ctx`)}</details>`,
          );
    }
    if (sync.waits_before)
      body.push(
        `<p class="ref-sub">The call site waits before ${inline(str(sync.waits_before))}</p>`,
      );
    if (sync.result_schema)
      body.push(`<p class="ref-sub">Returns <code>${esc(str(sync.result_schema))}</code></p>`);
    const effects = arr(sync.effects_allowed).map(String);
    if (effects.length)
      body.push(
        `<p class="ref-sub">Effects</p><div class="field-enum">${effects.map((e) => `<code>${esc(e)}</code>`).join("")}</div>`,
      );
    const ops = arr(obj(f.ops_allowed).sync).map(String);
    if (ops.length)
      body.push(
        `<details class="field-children"><summary>${ops.length} Ops allowed</summary><div class="field-enum">${ops.map((o) => `<code>${esc(o)}</code>`).join("")}</div></details>`,
      );
    const ex = hookExample(f, data.script);
    body.push(
      code(env, [{ label: ex.source ?? "Example", lang: "ts", source: ex.code }], `hook-${i}`),
    );
    // the runner (30 §8.6) starts from the example above it
    body.push(tryitBox(` data-hook="${esc(id)}"`));
    parts.push(later(body.join("\n")));
  });
  return { html: parts.join("\n"), toc };
}

async function webhooksPage(file: string, markdown: string, data: RefData, env: RenderEnv) {
  const events = arr(data.webhooks?.events).map(obj);
  if (!events.length) return null;
  // the markdown's own per-event examples are replaced by the sections below
  const cut = markdown.split(/^## Examples\b/m)[0];
  const r = await renderMarkdown(file, cut, env);
  const toc = [...r.toc];
  const ctx = ctxFor({});
  const parts = [r.html, heading("h2", "events", "Events", toc, "Events")];
  events.forEach((e, i) => {
    const type = str(e.type);
    parts.push(heading("h3", type, `<code>${esc(type)}</code>`, toc, type));
    parts.push(`<p class="ref-lead">${inline(str(e.description))}</p>`);
    const body: string[] = [];
    body.push(
      `<div class="chips">${chip("Scope", str(e.scope))}${e.subscribable ? chip("", "subscribable") : ""}</div>`,
    );
    const schema = obj(e.schema);
    const props = obj(schema.properties);
    if (Object.keys(props).length) body.push(fieldList(props, [], `${type}.data.object`, ctx));
    body.push(
      code(env, [{ label: "data.object", lang: "json", source: json(e.example) }], `wh-${i}`),
    );
    // sign and verify (30 §8.7) a delivery of the example above it
    body.push(tryitBox(` data-webhook="${esc(type)}"`));
    parts.push(later(body.join("\n")));
  });
  return { html: parts.join("\n"), toc };
}

/** The script globals: signature, doc, type page, each member with its signature, doc and first example. */
async function scriptsPage(file: string, markdown: string, data: RefData, env: RenderEnv) {
  const globals = arr(data.script.globals).map(obj);
  if (!globals.length) return null;
  const r = await renderMarkdown(file, markdown.split(/^### /m)[0], env);
  const toc = [...r.toc];
  const parts = [r.html];
  const example = (ex: Obj, group: string) =>
    code(env, [{ label: str(ex.source) || "Example", lang: "ts", source: str(ex.code) }], group);
  globals.forEach((g, i) => {
    const name = str(g.name);
    // ids are the markdown's heading slugs, so links into this page keep working
    parts.push(heading("h2", name, `<code>${esc(name)}</code>`, toc, name));
    if (g.doc) parts.push(`<p class="ref-lead">${inline(str(g.doc))}</p>`);
    const body: string[] = [];
    body.push(code(env, [{ label: str(g.kind), lang: "ts", source: str(g.signature) }], `g-${i}`));
    const page = str(g.page);
    if (page && g.kind === "const")
      body.push(
        `<p class="ref-sub">Type <a href="${esc(href(env, `reference/scripts/${page.replace(/\.md(#|$)/, "$1")}`))}"><code>${esc(str(g.type))}</code></a></p>`,
      );
    const members = arr(g.members).map(obj);
    if (members.length)
      body.push(
        `<div class="fields">${members
          .map((m) => {
            const id = `${name}.${str(m.name)}`;
            const ex = obj(arr(m.examples)[0]);
            return `<div class="field" id="${esc(id)}"><div class="field-head"><a class="field-name" href="#${esc(id)}">${esc(str(m.name))}${m.optional ? "?" : ""}</a><span class="field-type">${esc(str(m.kind))}</span></div><div class="field-desc"><code>${esc(str(m.signature))}</code></div>${m.doc ? `<div class="field-desc">${inline(str(m.doc))}</div>` : ""}${ex.code ? `<details class="field-children"><summary>Example</summary>${example(ex, `m-${i}-${str(m.name)}`.replace(/[^\w-]/g, "_"))}</details>` : ""}</div>`;
          })
          .join("")}</div>`,
      );
    const ex = obj(arr(g.examples)[0]);
    if (ex.code) body.push(example(ex, `ge-${i}`));
    // a client SDK snippet runs in the customer's app, not in a script
    if (ex.code && !/\binit\(\s*["'`]ket_pk_/.test(str(ex.code)))
      body.push(tryitBox(` data-script="${esc(name)}" data-source="${esc(str(ex.source))}"`));
    parts.push(later(body.join("\n")));
  });
  return { html: parts.join("\n"), toc };
}

/** One env var as a field row: name, type and required on one line, meaning under it, then default and values. */
function envField(v: Obj): string {
  const id = str(v.name).toLowerCase();
  const values = arr(v.values).map(String);
  const req = v.required === true ? "required" : v.required ? `required ${str(v.required)}` : "";
  const meta: string[] = [];
  if (v.default !== null && v.default !== undefined && v.default !== "")
    meta.push(`Default <code>${esc(str(v.default))}</code>`);
  if (v.example) meta.push(`Example <code>${esc(str(v.example))}</code>`);
  if (v.setting) meta.push(`setting, ${esc(str(v.setting))}`);
  if (v.secret && v.type !== "secret") meta.push("secret");
  if (v.compose_only) meta.push("compose only");
  return `<div class="field" id="${esc(id)}"><div class="field-head"><a class="field-name" href="#${esc(id)}">${esc(str(v.name))}</a><span class="field-type">${esc(str(v.type))}</span>${req ? `<span class="field-required">${esc(req)}</span>` : ""}</div>${v.meaning ? `<div class="field-desc">${inline(str(v.meaning))}</div>` : ""}${meta.length ? `<div class="field-meta">${meta.join(" · ")}</div>` : ""}${values.length ? `<div class="field-enum">${values.map((x) => `<code>${esc(x)}</code>`).join("")}</div>` : ""}</div>`;
}

/** The env vars: the markdown's prose and group headings, each table replaced by field rows (a 4-column table
 * does not fit the prose width). Groups are the markdown's `##` sections in order. */
async function envPage(file: string, markdown: string, data: RefData, env: RenderEnv) {
  if (!data.config.length) return panelPage("env", file, markdown, env);
  const groups: Obj[][] = [];
  for (const v of data.config) {
    const last = groups.at(-1);
    if (last && last[0].group === v.group) last.push(v);
    else groups.push([v]);
  }
  const r = await renderMarkdown(file, markdown.replace(/^\|.*\n?/gm, ""), env);
  let i = 0;
  const html = r.html.replace(/<\/h2>/g, () => {
    const vs = groups[i++] ?? [];
    return `</h2>${vs.length ? `<div class="fields">${vs.map(envField).join("")}</div>` : ""}`;
  });
  // the .env panel (30 §8.8) above the first group, as panelPage places it
  const at = html.indexOf("<h2");
  const box = tryitBox(' data-env=""');
  return {
    html: at > 0 ? `${html.slice(0, at)}${box}\n${html.slice(at)}` : html + box,
    toc: r.toc,
  };
}
