import "fake-indexeddb/auto";
import { IDBFactory } from "fake-indexeddb";
import { afterEach, vi } from "vitest";
import { closeAll, unstubLocks } from "./helpers.ts";

afterEach(async () => {
  vi.useRealTimers();
  await closeAll();
  unstubLocks();
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
  globalThis.indexedDB = new IDBFactory();
  if (typeof document === "undefined") return; // a node-environment test
  localStorage.clear();
  sessionStorage.clear();
  for (const c of document.cookie.split(";")) {
    // biome-ignore lint/suspicious/noDocumentCookie: clearing test cookies
    document.cookie = `${c.split("=")[0].trim()}=; max-age=0; path=/`;
  }
});
