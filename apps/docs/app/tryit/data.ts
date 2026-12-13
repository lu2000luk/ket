// The panels' per-version data (`tryit/build.ts`), each file a lazy same-origin chunk.
import type { TryitData } from "./build.ts";

const files = import.meta.glob("../../.data/*/tryit/*.json", { import: "default" });

const version = () =>
  (globalThis as { __KET_DOCS__?: { version?: string } }).__KET_DOCS__?.version || "latest";

export async function tryitData<K extends keyof TryitData>(name: K): Promise<TryitData[K]> {
  const f = files[`../../.data/${version()}/tryit/${name}.json`];
  if (!f) throw new Error(`try-it data missing: ${name}`);
  return (await f()) as TryitData[K];
}
