// `docs_script_api` (30 §10.1): one symbol of `@ket/script-types` from `script-api.json` (#601) as d.ts text with
// its JSDoc. A symbol is a global (`utils`), an interface or type (`KetEvent`, `Ket.Utils`), a member path
// (`utils.kv`, `Utils.now`) or a bare member name (`now`), like `Ket.Docs.script_api/1` on an instance.

interface Member {
  name: string;
  signature: string;
  type?: string;
  doc?: string;
}
interface Iface {
  doc?: string;
  extends?: string[];
  members?: Member[];
}
interface Global {
  name: string;
  kind: string;
  type?: string;
  signature: string;
  doc?: string;
}
interface Decl {
  name: string;
  doc?: string;
  code: string;
}

const jsdoc = (doc: string | undefined, indent = "") =>
  doc?.trim()
    ? `${indent}/**\n${doc
        .trim()
        .split("\n")
        .map((l) => `${indent} * ${l}`.trimEnd())
        .join("\n")}\n${indent} */\n`
    : "";

// `Ket.HookDef<C, R>` → `HookDef`
const typeName = (t: string | undefined) =>
  (t ?? "")
    .replace(/^Ket\./, "")
    .replace(/[<[].*$/s, "")
    .trim();

export function lookupSymbol(api: Record<string, unknown>, symbol: string): string | null {
  const globals = (Array.isArray(api.globals) ? api.globals : []) as Global[];
  const ifaces = (api.interfaces ?? {}) as Record<string, Iface>;
  const decls = ((Array.isArray(api.sections) ? api.sections : []) as { decls?: Decl[] }[]).flatMap(
    (s) => s.decls ?? [],
  );

  const ifaceText = (name: string, i: Iface) =>
    `${jsdoc(i.doc)}interface ${name}${i.extends?.length ? ` extends ${i.extends.join(", ")}` : ""} {\n${(
      i.members ?? []
    )
      .map((m) => `${jsdoc(m.doc, "  ")}  ${m.signature};`)
      .join("\n")}\n}`;
  const memberOf = (name: string, member: string, seen = new Set<string>()): Member | null => {
    const i = ifaces[name];
    if (!i || seen.has(name)) return null;
    seen.add(name);
    return (
      i.members?.find((m) => m.name === member) ??
      (i.extends ?? []).reduce<Member | null>(
        (hit, e) => hit ?? memberOf(typeName(e), member, seen),
        null,
      )
    );
  };
  const single = (name: string): string | null => {
    const g = globals.find((x) => x.name === name);
    if (g) return `${jsdoc(g.doc)}declare ${g.kind === "const" ? "const " : ""}${g.signature};`;
    const n = typeName(name);
    if (ifaces[n]) return ifaceText(n, ifaces[n]);
    const d = decls.find((x) => x.name === n);
    return d ? `${jsdoc(d.doc)}${d.code}` : null;
  };

  const parts = symbol
    .replace(/^Ket\./, "")
    .split(".")
    .filter(Boolean);
  if (!parts.length) return null;
  if (parts.length === 1) {
    const hit = single(parts[0]);
    if (hit) return hit;
  } else {
    // walk: the first part's type, then each member's type
    let owner = globals.find((g) => g.name === parts[0])
      ? typeName(globals.find((g) => g.name === parts[0])?.type)
      : typeName(parts[0]);
    let m: Member | null = null;
    for (const p of parts.slice(1)) {
      m = owner ? memberOf(owner, p) : null;
      if (!m) break;
      owner = typeName(m.type);
    }
    if (m) return `${jsdoc(m.doc)}${m.signature};`;
  }
  // a bare member name anywhere
  const last = parts[parts.length - 1];
  for (const [, i] of Object.entries(ifaces)) {
    const m = i.members?.find((x) => x.name === last);
    if (m) return `${jsdoc(m.doc)}${m.signature};`;
  }
  return parts.length > 1 ? single(last) : null;
}
