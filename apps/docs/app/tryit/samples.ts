// The REST panel's code tabs (30 §8.4): the request the form builds, as curl, `@ket/api`, Python, Go and HTTPie
// against a real instance. Placeholders only (`<your-ket-url>`, `<ket_sk_...>`); nothing here is ever sent.
import { toRequest } from "../mock/request.ts";
import type { MockOp, Obj } from "../mock/types.ts";

export const URL_PLACEHOLDER = "<your-ket-url>";
export const KEY_PLACEHOLDER = "<ket_sk_...>";

export interface SampleOptions {
  /** `Idempotency-Key` to send */
  idempotencyKey?: string;
  /** no `Authorization` (the public routes) */
  public?: boolean;
}

export type SampleLang = "curl" | "ts" | "python" | "go" | "httpie";
export const SAMPLE_LANGS: { id: SampleLang; label: string }[] = [
  { id: "curl", label: "cURL" },
  { id: "ts", label: "TypeScript" },
  { id: "python", label: "Python" },
  { id: "go", label: "Go" },
  { id: "httpie", label: "HTTPie" },
];

const sq = (s: string) => `'${s.replace(/'/g, "'\\''")}'`;
const dq = (s: string) => JSON.stringify(s);

export function codeSample(
  lang: SampleLang,
  op: Pick<MockOp, "id" | "method" | "path">,
  input: Obj,
  o: SampleOptions = {},
): string {
  const req = toRequest(op, input);
  const url = URL_PLACEHOLDER + req.url;
  const body = req.body && Object.keys(req.body).length ? req.body : null;
  const headers: [string, string][] = [];
  if (!o.public) headers.push(["Authorization", `Bearer ${KEY_PLACEHOLDER}`]);
  if (body) headers.push(["Content-Type", "application/json"]);
  if (o.idempotencyKey) headers.push(["Idempotency-Key", o.idempotencyKey]);
  const json = body ? JSON.stringify(body, null, 2) : "";

  switch (lang) {
    case "curl": {
      const lines = [`curl -X ${req.method} ${dq(url)}`];
      for (const [k, v] of headers) lines.push(`  -H ${dq(`${k}: ${v}`)}`);
      if (body) lines.push(`  -d ${sq(JSON.stringify(body))}`);
      return lines.join(" \\\n");
    }
    case "ts": {
      const call = `await api.op(${dq(op.id)}, ${JSON.stringify(input, null, 2)}${o.idempotencyKey ? `, { idempotencyKey: ${dq(o.idempotencyKey)} }` : ""});`;
      return [
        'import { createClient } from "@ket/api";',
        "",
        `const api = createClient({ baseUrl: ${dq(URL_PLACEHOLDER)}${o.public ? "" : `, apiKey: ${dq(KEY_PLACEHOLDER)}`} });`,
        `const result = ${call}`,
      ].join("\n");
    }
    case "python": {
      const h = headers.filter(([k]) => k !== "Content-Type");
      const args = [`    ${dq(url)},`];
      if (h.length)
        args.push(`    headers={${h.map(([k, v]) => `${dq(k)}: ${dq(v)}`).join(", ")}},`);
      if (body) args.push(`    json=${pyLiteral(body, 4)},`);
      return [
        "import requests",
        "",
        `r = requests.${req.method.toLowerCase()}(`,
        ...args,
        ")",
        "print(r.status_code, r.json())",
      ].join("\n");
    }
    case "go":
      return [
        "package main",
        "",
        "import (",
        '\t"fmt"',
        '\t"io"',
        '\t"net/http"',
        ...(body ? ['\t"strings"'] : []),
        ")",
        "",
        "func main() {",
        ...(body ? [`\tbody := strings.NewReader(\`${json.replace(/`/g, '` + "`" + `')}\`)`] : []),
        `\treq, err := http.NewRequest(${dq(req.method)}, ${dq(url)}, ${body ? "body" : "nil"})`,
        "\tif err != nil {",
        "\t\tpanic(err)",
        "\t}",
        ...headers.map(([k, v]) => `\treq.Header.Set(${dq(k)}, ${dq(v)})`),
        "\tres, err := http.DefaultClient.Do(req)",
        "\tif err != nil {",
        "\t\tpanic(err)",
        "\t}",
        "\tdefer res.Body.Close()",
        "\tout, _ := io.ReadAll(res.Body)",
        "\tfmt.Println(res.Status, string(out))",
        "}",
      ].join("\n");
    case "httpie": {
      const parts = [`http ${req.method} ${dq(url)}`];
      for (const [k, v] of headers) if (k !== "Content-Type") parts.push(`  ${sq(`${k}:${v}`)}`);
      for (const [k, v] of Object.entries(body ?? {}))
        parts.push(
          typeof v === "string" ? `  ${sq(`${k}=${v}`)}` : `  ${sq(`${k}:=${JSON.stringify(v)}`)}`,
        );
      return parts.join(" \\\n");
    }
  }
}

/** A JSON value as a Python literal (True/False/None), indented like `json.dumps(indent=4)`. */
export function pyLiteral(v: unknown, indent = 0): string {
  const pad = " ".repeat(indent + 4);
  const end = " ".repeat(indent);
  if (v === null) return "None";
  if (v === true) return "True";
  if (v === false) return "False";
  if (typeof v === "string") return JSON.stringify(v);
  if (typeof v === "number") return String(v);
  if (Array.isArray(v))
    return v.length
      ? `[\n${v.map((x) => pad + pyLiteral(x, indent + 4)).join(",\n")},\n${end}]`
      : "[]";
  const entries = Object.entries(v as Obj);
  return entries.length
    ? `{\n${entries.map(([k, x]) => `${pad}${JSON.stringify(k)}: ${pyLiteral(x, indent + 4)}`).join(",\n")},\n${end}}`
    : "{}";
}

/** Client configs for an MCP server (07 §4.3; the same snippets as guides/mcp.md). */
export function mcpSnippets(toolsets?: string): { id: string; label: string; code: string }[] {
  const url = `${URL_PLACEHOLDER}/mcp${toolsets && toolsets !== "core" ? `?toolsets=${toolsets}` : ""}`;
  const auth = "Bearer <ket_pat_...>";
  return [
    {
      id: "claude",
      label: "Claude Code",
      code: `claude mcp add --transport http ket ${dq(url)} --header ${dq(`Authorization: ${auth}`)}`,
    },
    {
      id: "cursor",
      label: "Cursor",
      code: JSON.stringify(
        { mcpServers: { ket: { url, headers: { Authorization: auth } } } },
        null,
        2,
      ),
    },
    {
      id: "vscode",
      label: "VS Code",
      code: JSON.stringify(
        { servers: { ket: { type: "http", url, headers: { Authorization: auth } } } },
        null,
        2,
      ),
    },
  ];
}
