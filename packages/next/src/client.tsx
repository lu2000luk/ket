"use client";
// @ket/next/client: the browser side. Hydrates @ket/react from the server's bootstrap blob, so the
// server render and the first client render read the same values (no mismatch, no flicker).
import type { KetOptions } from "@ket/js";
import { KetProvider } from "@ket/react";
import { type ReactNode, useState } from "react";

export * from "@ket/react";

/** What `getBootstrap()` returns, as Next serializes it into the page. */
export type BootstrapBlob = NonNullable<KetOptions["bootstrap"]>;

export interface KetNextProviderProps {
  apiKey: `ket_pk_${string}`;
  options: KetOptions;
  /** The blob of `getBootstrap()` from the layout or page (a Server Component). */
  bootstrap?: BootstrapBlob;
  children?: ReactNode;
}

/** `<KetProvider>` with `options.bootstrap` set from the server's blob (read once, on mount). */
export function KetNextProvider({ apiKey, options, bootstrap, children }: KetNextProviderProps) {
  // "ket_aid" is ANON_COOKIE of the server entry, which this browser entry does not import.
  const [o] = useState(() => ({
    anonymousIdCookie: "ket_aid",
    ...options,
    ...(bootstrap ? { bootstrap } : {}),
  }));
  return (
    <KetProvider apiKey={apiKey} options={o}>
      {children}
    </KetProvider>
  );
}
