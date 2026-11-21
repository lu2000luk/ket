// Shared by the tests: a fake fetch that records what is sent, and a server client with local rules.
import { init, type KetServer } from "@ket/js/node";
import { vi } from "vitest";

export type Sent = { path: string; body: string | Uint8Array | null };
export const sent: Sent[] = [];
export const fetchMock = () => {
  sent.length = 0;
  vi.stubGlobal("fetch", async (u: string | URL, i?: RequestInit) => {
    const path = new URL(String(u)).pathname;
    sent.push({ path, body: (i?.body as string | Uint8Array) ?? null });
    const body = path === "/f/v1/evaluate" ? { version: 1, flags: {} } : { accepted: 1 };
    return new Response(JSON.stringify(body), { headers: { "content-type": "application/json" } });
  });
};

export const flag = (key: string, serve: string) => ({
  key,
  id: `flg_${key}`,
  type: "string",
  fv: 1,
  locality: "local",
  salt: "s",
  enabled: true,
  clientVisible: true,
  variants: [
    ["a", "A"],
    ["b", "B"],
  ],
  off: "a",
  prereq: [],
  targets: [],
  rules: [],
  default: { serve },
  bucketBy: "user",
  track: true,
  exp: null,
});
export const RULES = {
  v: 1,
  version: 4,
  flags: [flag("theme", "b")],
  sets: {},
  regex: {},
  segments: {},
};

export const made: KetServer[] = [];
export const server = () => {
  const k = init("ket_sk_next", {
    host: "https://ket.test",
    flushIntervalMs: 3_600_000,
    flags: { rules: RULES as never },
    crashes: { uncaught: false },
  });
  made.push(k);
  return k;
};
export const shutdownAll = async () => {
  for (const k of made.splice(0)) await k.shutdown(0);
  vi.unstubAllGlobals();
};

export const crashOf = (s: Sent) => JSON.parse(String(s.body).split("\n")[2]);
