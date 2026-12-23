// The legal PDF worker's entry (plan 22 §14.5): Ket.Scripts.Render serves this bundle beside the chart worker, under
// its own `ket-legal:<sha>` key, on the sandbox pool with no bridge context. `call.input` is a LegalInput (a new
// document), `{info: {pdf, text}}` (the pages of an uploaded file) or `{stamp: {pdf, ...StampInput}}` (the signed
// file), each with optional `fonts` (base64 TrueType fallbacks from KET_RENDER_FONTS_DIR). Files are base64.
import { WorkerEntrypoint } from "cloudflare:workers";
import bold from "../fonts/Inter-Bold.ttf";
import regular from "../fonts/Inter-Regular.ttf";
import flow from "../fonts/KetHand-Flow.ttf";
import hand from "../fonts/KetHand-Ink.ttf";
import note from "../fonts/KetHand-Note.ttf";
import { type LegalInput, legalPdf, MissingGlyphs } from "./legal.ts";
import { UnreadablePdf } from "./read.ts";
import { pdfInfo, type StampInput, stampPdf } from "./stamp.ts";

type Input = (
  | LegalInput
  | { info: { pdf: string | null; text: string } }
  | { stamp: StampInput & { pdf: string } }
) & { fonts?: { name: string; data: string }[] };

const HANDS = [
  { name: "KetHand-Flow", data: flow },
  { name: "KetHand-Note", data: note },
  { name: "KetHand-Ink", data: hand },
];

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

  async invoke(call: { input?: Input }) {
    try {
      const input = call.input as Input;
      const files = [
        { name: "Inter-Regular", data: regular },
        { name: "Inter-Bold", data: bold },
        ...(input?.fonts ?? []).map((f) => ({ name: f.name, data: decode(f.data) })),
      ];
      let result: object;
      if ("info" in input) {
        const { pdf, text } = input.info;
        result = await pdfInfo(pdf === null ? null : decode(pdf), text, files);
      } else if ("stamp" in input) {
        const out = await stampPdf(decode(input.stamp.pdf), input.stamp, files, HANDS);
        result = { ...out, update: encode(out.update) };
      } else {
        const out = legalPdf(input, files);
        result = { ...out, pdf: encode(out.pdf) };
      }
      return { result, logs: [], effects: [] };
    } catch (e) {
      // the characters are data for the caller's message, not a crash
      if (e instanceof MissingGlyphs)
        return { result: { missing: e.chars }, logs: [], effects: [] };
      if (e instanceof UnreadablePdf)
        return { result: { unreadable: e.message }, logs: [], effects: [] };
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
