// Public links and embeds (`shl_`, `shares.*`, 08 §2.14): what members see of a share, what `shares.view` returns
// to an anonymous viewer, and the snippets the share dialog hands out.

import type { Range } from "@/components/filter-bar";
import type { IconSpec } from "@/components/icons/entity-icon";
import type { Viz } from "@/components/insights/result-view";
import type { Interval } from "@/lib/insights/types";

export type ShareMode = "link" | "embed";
export type ShareStatus = "active" | "expired" | "revoked";
export type ShareExportFormat = "csv" | "xlsx" | "png" | "pdf";

export interface Share {
  id: string;
  org_id: string;
  project_id: string;
  env_id: string;
  target_type: "dashboard" | "insight";
  target_id: string;
  target_name: string | null;
  mode: ShareMode;
  label: string | null;
  token_hint: string;
  signed: boolean;
  allowed_origins: string[];
  locked_filters: Record<string, unknown>[];
  max_range_days: number;
  /** viewers may download files (`shares.export`, 15 §6.9) */
  allow_export?: boolean;
  export_formats?: ShareExportFormat[];
  status: ShareStatus;
  expires_at: string;
  revoked_at: string | null;
  last_viewed_at: string | null;
  created_by: string;
  created_at: string;
}

export interface CreatedShare {
  share: Share;
  token: string;
  url: string;
  embed_secret: string | null;
}

export interface SharedTile {
  id: string;
  type: "insight" | "stat" | "text" | "view";
  title: string | null;
  w: number;
  h: number;
  text?: string | null;
  viz?: Record<string, unknown> | null;
  insight: { name: string; description?: string | null; kind: string; viz?: Viz | null } | null;
  available: boolean;
}

export interface SharedView {
  share: {
    mode: ShareMode;
    expires_at: string;
    max_range_days: number;
    timezone: string;
    /** what `shares.export` downloads here; empty (or absent) when the link allows none */
    export_formats?: ShareExportFormat[];
  };
  target: {
    type: "dashboard" | "insight";
    id: string;
    name: string;
    /** owner item 3n */
    icon?: IconSpec | null;
    description?: string | null;
    interval?: Interval | null;
    tiles: SharedTile[];
  };
  range: Range;
  ranges: Range[];
  result: unknown;
}

/** The signed-embed params of an embed URL (08 §2.14), passed through to `shares.view` as they came. */
export interface SignedParams {
  exp?: number;
  filters?: string;
  sig?: string;
}

/** Expiry choices of the share dialog, in days. */
export const EXPIRIES = [7, 30, 90, 365] as const;
/**
 * The download formats a share can offer viewers: PDF stays out until the server renders it (`shares.export`
 * answers `unavailable`); PNG is drawn here from the server's SVG chart.
 */
export const EXPORT_FORMATS = [
  "csv",
  "xlsx",
  "png",
] as const satisfies readonly ShareExportFormat[];

/** The sync answer of `shares.export` with `inline: true`. */
export interface ShareExportFile {
  name: string;
  content_type: string;
  content_base64?: string;
  url: string;
}

/** The bytes of a base64 file as a Blob. */
export function base64Blob(b64: string, type: string): Blob {
  const bin = atob(b64);
  const bytes = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
  return new Blob([bytes], { type });
}

/** Saves a Blob through a temporary object URL. */
export function saveBlob(blob: Blob, filename: string) {
  const url = URL.createObjectURL(blob);
  const a = document.createElement("a");
  a.href = url;
  a.download = filename;
  a.click();
  // revoking right after click() can cancel the download in Firefox and Safari
  setTimeout(() => URL.revokeObjectURL(url), 1000);
}

/** Rasterizes an SVG document to a PNG of `width` × `height` CSS px at `scale`. */
export async function svgToPng(svg: Blob, width: number, height: number, scale = 2): Promise<Blob> {
  const url = URL.createObjectURL(svg);
  try {
    const img = new Image(width, height);
    await new Promise<void>((ok, fail) => {
      img.onload = () => ok();
      img.onerror = () => fail(new Error("the chart image did not load"));
      img.src = url;
    });
    const canvas = document.createElement("canvas");
    canvas.width = width * scale;
    canvas.height = height * scale;
    const ctx = canvas.getContext("2d");
    if (!ctx) throw new Error("no canvas");
    ctx.scale(scale, scale);
    ctx.drawImage(img, 0, 0, width, height);
    return await new Promise<Blob>((ok, fail) =>
      canvas.toBlob((b) => (b ? ok(b) : fail(new Error("no PNG"))), "image/png"),
    );
  } finally {
    URL.revokeObjectURL(url);
  }
}

/** Range caps a viewer may pick up to, in days. */
export const MAX_RANGES = [1, 7, 30, 90] as const;

const ESCAPES: Record<string, string> = { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" };
const escapeAttr = (s: string) => s.replace(/[&<>"]/g, (c) => ESCAPES[c] ?? c);

/** The iframe snippet of an embed URL. */
export const iframeSnippet = (url: string, title: string) =>
  `<iframe src="${escapeAttr(url)}" title="${escapeAttr(title)}" width="100%" height="600" style="border:0" loading="lazy"></iframe>`;

/** How the customer's backend signs an embed URL (Node), for a signed embed. */
export const signingSnippet = (url: string) => `import { createHmac } from "node:crypto";

const BASE = "${url}";

// KET_EMBED_SECRET: the embed key shown once when the embed was created.
// filters: Ket insight filters the viewer is locked to, e.g. [{ prop: "tenant", op: "eq", value: "acme" }]
export function signedEmbedUrl(filters = []) {
  const token = new URL(BASE).pathname.split("/").pop();
  const exp = Math.floor(Date.now() / 1000) + 3600; // at most 24 h ahead
  const f = filters.length ? Buffer.from(JSON.stringify(filters)).toString("base64url") : "";
  const sig = createHmac("sha256", process.env.KET_EMBED_SECRET)
    .update(\`\${token}.\${exp}.\${f}\`)
    .digest("base64url");
  return \`\${BASE}?exp=\${exp}\${f ? \`&filters=\${f}\` : ""}&sig=\${sig}\`;
}
`;

/**
 * A limiter running at most `max` calls at once, the rest in order. A finishing call hands its slot straight to
 * the next one, so a call started in between cannot push the count over `max`.
 */
export function limiter(max: number) {
  let running = 0;
  const waiting: (() => void)[] = [];
  return async <T>(fn: () => Promise<T>): Promise<T> => {
    if (running < max) running++;
    else await new Promise<void>((go) => waiting.push(go));
    try {
      return await fn();
    } finally {
      const next = waiting.shift();
      if (next) next();
      else running--;
    }
  };
}

/** Parses comma or newline separated origins; the server checks each one too. */
export const parseOrigins = (text: string) =>
  text
    .split(/[\s,]+/)
    .map((o) => o.trim().replace(/\/+$/, ""))
    .filter(Boolean);

// same rule as the server's Ket.Insights.Shares.origin?/1 (CSP source syntax)
const ORIGIN =
  /^(?:\*|https?:\/\/(?:(?:\*\.)?[a-z0-9-]+(?:\.[a-z0-9-]+)*|\[[0-9a-f:.]+\])(?::\d{1,5})?)$/i;

/** Whether `o` is `*` (any site), an origin `https://host[:port]` or `https://*.domain`. */
export const isOrigin = (o: string) => ORIGIN.test(o);
