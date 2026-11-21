import type { KetPluginApi } from "../types.ts";
import { byteLen } from "../util.ts";
import { cleanUrl } from "./url.ts";

// 02 §3.1.
const CLICKABLE = 'a, button, input[type="submit"], [role="button"], [data-ket-capture]';
const NO_CAPTURE = "[data-ket-no-capture], .ket-no-capture";
const MASK = '[data-ket-mask], input, textarea, [contenteditable]:not([contenteditable="false"])';
const FIELD = "input, select, textarea";
const ATTRS = ["id", "name", "type", "role", "href"];
const MAX_TEXT = 255;
const MAX_DEPTH = 10;
const MAX_CHAIN = 1024;
const RAGE_N = 3;
const RAGE_MS = 1000;
const RAGE_PX = 30;

const q = (s: string) => s.slice(0, 200).replace(/\\/g, "\\\\").replace(/"/g, '\\"');

const nth = (el: Element) => {
  let n = 1;
  for (let s = el.previousElementSibling; s; s = s.previousElementSibling) n++;
  return n;
};

/** `$elements_chain`: `tag.c1.c2:attr="v"nth-child="n"`, innermost first, `;`-joined, ≤ 10 deep, ≤ 1 KiB. */
export function elementsChain(el: Element): string {
  let out = "";
  for (
    let n: Element | null = el, d = 0;
    n && n !== document.documentElement && d < MAX_DEPTH;
    d++
  ) {
    let part = n.tagName.toLowerCase();
    for (const c of Array.from(n.classList).slice(0, 10)) part += `.${c}`;
    part += ":";
    for (const a of ATTRS) {
      const v = n.getAttribute(a);
      if (v != null) part += `${a}="${q(a === "href" ? cleanUrl(v) : v)}"`;
    }
    part += `nth-child="${nth(n)}"`;
    const next = out ? `${out};${part}` : part;
    if (byteLen(next) > MAX_CHAIN) break;
    out = next;
    n = n.parentElement;
  }
  return out;
}

/** textContent (no layout, unlike innerText), whitespace collapsed, masked under `MASK`. */
function text(el: Element): string {
  const t = (el.textContent ?? "").replace(/\s+/g, " ").trim().slice(0, MAX_TEXT);
  return el.closest(MASK) ? t.replace(/\S/g, "*") : t;
}

const targetOf = (e: Event): Element | null => {
  const t = e.target as Node | null;
  const el = t && t.nodeType === 1 ? (t as Element) : (t?.parentElement ?? null);
  return el && !el.closest(NO_CAPTURE) ? el : null;
};

const fieldNames = (form: HTMLFormElement) => [
  ...new Set(
    Array.from(form.elements)
      .filter((f) => !f.closest(NO_CAPTURE))
      .map((f) => (f as HTMLInputElement).name)
      .filter(Boolean),
  ),
];

/** `$autocapture` clicks, form submits and field changes, and `$rageclick`; never input values. */
export function interactionsPlugin(api: KetPluginApi): () => void {
  const { clicks, rageClicks, forms } = api.autocapture;
  const here = () => cleanUrl(location.href);
  let ring: { x: number; y: number; t: number }[] = [];

  const onClick = (e: Event) => {
    const el = targetOf(e);
    if (!el) return;
    if (clicks) {
      const hit = el.closest(CLICKABLE);
      if (hit && !hit.closest(NO_CAPTURE)) {
        const t = text(hit);
        api.capture("$autocapture", {
          $event_type: "click",
          $elements_chain: elementsChain(hit),
          ...(t ? { $el_text: t } : {}),
          $current_url: here(),
        });
      }
    }
    if (rageClicks) {
      const { clientX: x, clientY: y } = e as MouseEvent;
      const now = api.now();
      ring = ring.filter((p) => now - p.t <= RAGE_MS && Math.hypot(p.x - x, p.y - y) <= RAGE_PX);
      ring.push({ x, y, t: now });
      if (ring.length >= RAGE_N) {
        ring = [];
        api.capture("$rageclick", { $elements_chain: elementsChain(el), $current_url: here() });
      }
    }
  };

  const onSubmit = (e: Event) => {
    const el = targetOf(e);
    if (!(el instanceof HTMLFormElement)) return;
    api.capture("$autocapture", {
      $event_type: "submit",
      $elements_chain: elementsChain(el),
      $form_fields: fieldNames(el),
      $current_url: here(),
    });
  };

  const onChange = (e: Event) => {
    const el = targetOf(e);
    if (!el?.matches(FIELD)) return;
    const name = (el as HTMLInputElement).name;
    api.capture("$autocapture", {
      $event_type: "change",
      $elements_chain: elementsChain(el),
      ...(name ? { $field_name: name } : {}),
      $current_url: here(),
    });
  };

  const opts = { capture: true, passive: true };
  const on: [string, (e: Event) => void][] = [];
  if (clicks || rageClicks) on.push(["click", onClick]);
  if (forms) on.push(["submit", onSubmit], ["change", onChange]);
  for (const [t, f] of on) document.addEventListener(t, f, opts);
  return () => {
    for (const [t, f] of on) document.removeEventListener(t, f, opts);
  };
}
