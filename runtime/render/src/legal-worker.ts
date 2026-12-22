// The legal PDF worker's entry (plan 22 §14.5): Ket.Scripts.Render serves this bundle beside the chart worker, under
// its own `ket-legal:<sha>` key, on the sandbox pool with no bridge context. `call.input` is a LegalInput with
// optional `fonts` (base64 TrueType fallbacks from KET_RENDER_FONTS_DIR).
import { WorkerEntrypoint } from "cloudflare:workers";
import bold from "../fonts/Inter-Bold.ttf";
import regular from "../fonts/Inter-Regular.ttf";
import { type LegalInput, legalPdf, MissingGlyphs } from "./legal.ts";

type Input = LegalInput & { fonts?: { name: string; data: string }[] };

const decode = (b64: string) => Uint8Array.from(atob(b64), (c) => c.charCodeAt(0));
function encode(b: Uint8Array): string {
  let s = "";
  for (let i = 0; i < b.length; i += 0x8000) s += String.fromCharCode(...b.subarray(i, i + 0x8000));
  return btoa(s);
}

export default class LegalEntrypoint extends WorkerEntrypoint {
  ping(): string {
    return "pong";
  }

  manifest() {
    return { apiVersion: "legal", hooks: [], capabilities: {}, schedules: [] };
  }

  invoke(call: { input?: Input }) {
    try {
      const input = call.input as Input;
      const out = legalPdf(input, [
        { name: "Inter-Regular", data: regular },
        { name: "Inter-Bold", data: bold },
        ...(input?.fonts ?? []).map((f) => ({ name: f.name, data: decode(f.data) })),
      ]);
      return { result: { ...out, pdf: encode(out.pdf) }, logs: [], effects: [] };
    } catch (e) {
      // the characters are data for the caller's message, not a crash
      if (e instanceof MissingGlyphs)
        return { result: { missing: e.chars }, logs: [], effects: [] };
      const err = e as Error;
      return {
        result: null,
        error: { name: err.name, message: err.message },
        logs: [],
        effects: [],
      };
    }
  }
}
