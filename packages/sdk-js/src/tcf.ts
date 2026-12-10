// IAB TCF v2 (`consent: {tcf: true}`, 06 §5.3): the CMP's purposes 1+8/9, 1+7, 1+10 become a decision. A lazy
// chunk, so the core keeps its budget; `__tcfapi` answers a late listener with the current state.
import type { Purpose } from "./types.ts";

type TcData = {
  eventStatus?: string;
  gdprApplies?: boolean;
  tcString?: string;
  purpose?: { consents?: Record<string, boolean> };
};

/** Calls `cb(tcString, purposes)` per CMP decision; `purposes` is null when GDPR does not apply. */
export const listenTcf = (
  log: (...a: unknown[]) => void,
  cb: (tc: string | undefined, p: Partial<Record<Purpose, boolean>> | null) => void,
) => {
  const tcf = (globalThis as { __tcfapi?: (...a: unknown[]) => void }).__tcfapi;
  if (typeof tcf !== "function") return log("tcf: no __tcfapi on the page");
  tcf("addEventListener", 2, (d: TcData | null, ok: boolean) => {
    if (!ok || !d || !["tcloaded", "useractioncomplete"].includes(d.eventStatus ?? "")) return;
    const c = d.purpose?.consents ?? {};
    const p1 = !!c[1];
    cb(
      d.tcString,
      d.gdprApplies === false || !d.tcString
        ? null
        : {
            analytics: p1 && (!!c[8] || !!c[9]),
            marketing: p1 && !!c[7],
            personalization: p1 && !!c[10],
          },
    );
  });
};
