import { readdirSync, readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { expect, it } from "vitest";
import { STORAGE_KEYS } from "../src/storage-keys.ts";

const at = (p: string) => fileURLToPath(new URL(p, import.meta.url));
const src = readdirSync(at("../src"), { recursive: true, encoding: "utf8" })
  .filter((f) => f.endsWith(".ts") && f !== "storage-keys.ts")
  .map((f) => readFileSync(at(`../src/${f}`), "utf8"))
  .join("\n");

it("is the list the cookie policy of the server prints", () => {
  const json = readFileSync(at("../../../server/priv/legal/sdk-storage.json"), "utf8");
  expect(STORAGE_KEYS).toEqual(JSON.parse(json));
});

it("lists every name the SDK stores something under", () => {
  // `ket:${h}:s` → `ket:*:s`; the literals that look like one and are none
  const other =
    /^ket(:probe|:consent.*|:flags:rules:.*|-ui:.*|_[sp]k_.*|-send:.*|_ui_preview|_ref|-(user|session|conversation|message)-.*|-edge(-ray)?|-node|-consent.*|:)$/;
  const found = [
    ...src.matchAll(/["`(^\s;)](ket[:_-](?:\$\{(?:[^{}`]|\$\{[^}]*\}|`)*?\}|[\w:-])*)/g),
  ]
    .map((m) => (m[1] ?? "").replace(/\$\{.*\}/g, "*"))
    .filter((n) => !other.test(n));
  expect([...new Set(found)].filter((n) => !STORAGE_KEYS.some((k) => k.name === n))).toEqual([]);
  for (const k of STORAGE_KEYS)
    expect(
      src.includes(k.name.split("*").sort((a, b) => b.length - a.length)[0] ?? ""),
      k.name,
    ).toBe(true);
});
