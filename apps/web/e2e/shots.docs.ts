// Screenshot fixtures of Instance → Docs (#612, 30 §14.6, area `docs`): the docs container as agent source with
// bundles in every state and auto refresh, a bare install (only Bundled and Custom URL, no site), a custom MCP that
// fails with a long error and a failed test, and the help menu linking the docs site.
import type { Shot } from "./shots.manifest";

const AREA = "docs";
const NOW = Date.now();
const ago = (m: number) => new Date(NOW - m * 60_000).toISOString();

const setting = (key: string, value: unknown, extra: Record<string, unknown> = {}) => ({
  key,
  env_var: `KET_${key.toUpperCase()}`,
  type: "string",
  value,
  default: null,
  source: value == null ? "default" : "instance",
  restart: false,
  ...extra,
});

const settings = (mcp: string | null, auto = "daily", publicUrl: string | null = null) => ({
  restart_allowed: false,
  settings: [
    setting("docs_mcp", mcp),
    setting("docs_auto_refresh", auto, {
      type: "enum",
      options: ["off", "daily", "weekly"],
      default: "off",
      source: auto === "off" ? "default" : "instance",
    }),
    setting("docs_public_url", publicUrl),
    setting("docs_bundle_url", null),
  ],
});

const bundle = (id: string, commit: string, status: string, m: number, extra = {}) => ({
  id: `dcb_${id}`,
  version: "1.0",
  commit,
  built_at: ago(m + 600),
  sha256: "ab".repeat(32),
  bytes: 4_812_334 - m * 13,
  file_count: 1412,
  source_url: "http://ket-docs:3000/docs/bundles",
  status,
  error: null,
  created_at: ago(m),
  fetched_at: ago(m - 1),
  activated_at: status === "active" ? ago(m - 1) : null,
  activated_by: status === "active" ? "member:mem_1" : null,
  ...extra,
});

const BUNDLES = [
  bundle("01a", "8a14738c7e2f4b1d", "active", 180),
  bundle("01b", "be96fa2591c04e77", "ready", 1620),
  bundle("01c", "5bb8261e5d10aa3c", "failed", 3060, {
    error: "sha256 mismatch: the index says abab…, the download hashes to 9f3c…",
  }),
];

const status = (over: Record<string, unknown> = {}) => ({
  local: {
    source: "bundle",
    bundle_id: "dcb_01a",
    version: "1.0",
    commit: "8a14738c7e2f",
    files: 1412,
    nodes: [{ node: "ket@api-1", bundle_id: "dcb_01a", version: "1.0", error: null }],
  },
  remote: {
    configured: true,
    setting: "instance",
    url: "http://ket-docs:3000/docs/mcp",
    version: "1.0",
    latency_ms: 12,
    last_check_at: ago(2),
    error: null,
    breaker: "closed",
  },
  site: {
    upstream: "http://ket-docs:3000",
    upstream_healthy: true,
    upstream_latency_ms: 4,
    upstream_error: null,
    public_url: "https://docs.example.com",
    url: "https://ket.example.com/docs",
  },
  auto_refresh: {
    mode: "daily",
    source_url: "http://ket-docs:3000/docs/bundles",
    last_run_at: ago(180),
    next_run_at: ago(-1260),
  },
  ...over,
});

const BARE = status({
  local: {
    source: "bundled",
    bundle_id: null,
    version: "1.0",
    commit: null,
    files: 1398,
    nodes: [{ node: "ket@api-1", bundle_id: null, version: "1.0", error: null }],
  },
  remote: { configured: false, setting: null, url: null, breaker: "closed" },
  site: { upstream: null, public_url: null, url: null },
  auto_refresh: { mode: "off", source_url: null, last_run_at: null, next_run_at: null },
});

// as long as the URL field shows whole at 768 px (a text input scrolls its value, the harness counts that as clipping)
const CUSTOM_URL = "https://docs.internal.example-corp.com/ket/1.0/mcp";

export const DOCS_SHOTS: Shot[] = [
  {
    area: AREA,
    name: "admin-docs",
    route: "/admin/docs",
    waitFor: "8a14738c7e2f",
    ops: {
      "docs.status": status(),
      "instance_settings.get": settings("instance", "daily", "https://docs.example.com"),
      "docs.bundles_list": { bundles: BUNDLES, next: null },
    },
  },
  {
    area: AREA,
    name: "admin-docs-bare",
    route: "/admin/docs",
    waitFor: "Bundled",
    ops: {
      "docs.status": BARE,
      "instance_settings.get": settings(null, "off"),
      "docs.bundles_list": { bundles: [], next: null },
    },
  },
  {
    area: AREA,
    name: "admin-docs-custom-failing",
    route: "/admin/docs",
    waitFor: "Paused after failures",
    widths: [1280, 768],
    ops: {
      "docs.status": status({
        remote: {
          configured: true,
          setting: CUSTOM_URL,
          url: CUSTOM_URL,
          version: null,
          latency_ms: null,
          last_check_at: ago(1),
          error: "timeout after 5000 ms",
          breaker: "open",
        },
        local: {
          source: "bundle",
          bundle_id: "dcb_01a",
          version: "1.0",
          commit: "8a14738c7e2f",
          files: 1412,
          nodes: [
            { node: "ket@api-1", bundle_id: "dcb_01a", version: "1.0", error: null },
            {
              node: "ket@worker-2.internal.cluster.local",
              bundle_id: null,
              version: "1.0",
              error: "could not extract dcb_01a: object missing in storage",
            },
          ],
        },
        site: {
          upstream: "http://ket-docs:3000",
          upstream_healthy: false,
          upstream_latency_ms: null,
          upstream_error: "connection refused",
          public_url: null,
          url: "https://ket.example.com/docs",
        },
      }),
      "instance_settings.get": settings(CUSTOM_URL),
      "docs.bundles_list": { bundles: BUNDLES, next: null },
      "docs.mcp_test": {
        url: CUSTOM_URL,
        ok: false,
        protocol_version: null,
        server: null,
        version: null,
        tools: [],
        latency_ms: 5003,
        error: "timeout after 5000 ms",
      },
    },
    clicks: ["Test"],
  },
  {
    area: AREA,
    name: "help-menu",
    route: "/admin/docs",
    waitFor: "8a14738c7e2f",
    widths: [1280],
    instance: { docs_url: "https://ket.example.com/docs/" },
    ops: {
      "docs.status": status(),
      "instance_settings.get": settings("instance", "daily", "https://docs.example.com"),
      "docs.bundles_list": { bundles: BUNDLES, next: null },
    },
    clicks: ["Help and docs"],
  },
];
