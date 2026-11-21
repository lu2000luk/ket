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
const DEAD_MS = 2500;
const DOWNLOAD =
  /\.(pdf|zip|rar|7z|gz|tgz|bz2|dmg|exe|msi|pkg|deb|rpm|apk|ipa|iso|csv|xlsx?|docx?|pptx?|odt|ods|odp|rtf|txt|json|xml|mp3|wav|flac|mp4|mov|avi|mkv|webm|epub)$/i;
const EVENT_ATTR = "data-ket-event";
const PROP_ATTR = "data-ket-prop-";
const VALUE_ATTR = "data-ket-capture-value";

/** decodeURIComponent, or the raw text when it is malformed (`%E0`). */
const decodeSafe = (s: string) => {
  try {
    return decodeURIComponent(s);
  } catch {
    return s;
  }
};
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

const MASKED = "***";

/** Text of `el` without layout (unlike innerText): no-capture descendants are left out, masked ones are `***`. */
function rawText(el: Element): string {
  let out = "";
  for (const n of Array.from(el.childNodes)) {
    if (n.nodeType === 3) out += n.nodeValue ?? "";
    else if (n.nodeType !== 1) continue;
    else if ((n as Element).matches(NO_CAPTURE)) out += " ";
    else if ((n as Element).matches(MASK)) out += ` ${MASKED} `;
    else out += rawText(n as Element);
    if (out.length > MAX_TEXT * 4) break;
  }
  return out;
}

/** Whitespace collapsed, ≤ 255 chars; all of it masked under `MASK`. */
function text(el: Element): string {
  const t = rawText(el).replace(/\s+/g, " ").trim();
  return t && el.closest(MASK) ? MASKED : t.slice(0, MAX_TEXT);
}

const targetOf = (e: Event): Element | null => {
  const t = e.target as Node | null;
  const el = t && t.nodeType === 1 ? (t as Element) : (t?.parentElement ?? null);
  return el && !el.closest(NO_CAPTURE) ? el : null;
};

/** `data-ket-prop-<name>="v"` attributes of `el` as `{name: v}`. */
const tagProps = (el: Element) =>
  Object.fromEntries(
    Array.from(el.attributes)
      .filter((a) => a.name.startsWith(PROP_ATTR) && a.name.length > PROP_ATTR.length)
      .map((a) => [a.name.slice(PROP_ATTR.length), a.value.slice(0, MAX_TEXT)]),
  );

/** Values of the fields that opt in with `data-ket-capture-value`; never passwords or masked ones. */
const fieldValues = (form: HTMLFormElement) => {
  const out: Record<string, string> = {};
  for (const f of Array.from(form.elements) as HTMLInputElement[]) {
    if (!f.name || !f.hasAttribute(VALUE_ATTR) || f.type === "password") continue;
    if (f.closest(NO_CAPTURE) || f.closest("[data-ket-mask]")) continue;
    if ((f.type === "checkbox" || f.type === "radio") && !f.checked) continue;
    out[f.name] = String(f.value).slice(0, MAX_TEXT);
  }
  return out;
};

const fieldNames = (form: HTMLFormElement) => [
  ...new Set(
    Array.from(form.elements)
      .filter((f) => !f.closest(NO_CAPTURE))
      .map((f) => (f as HTMLInputElement).name)
      .filter(Boolean),
  ),
];

/**
 * `$autocapture` clicks, form submits and field changes, `$rageclick`, `$outbound_click`,
 * `$file_download`, `$dead_click`, and the app's own `data-ket-event` clicks and submits. Input
 * values are never captured unless a field opts in with `data-ket-capture-value`.
 */
export function interactionsPlugin(api: KetPluginApi): () => void {
  const { clicks, rageClicks, forms, outboundLinks, downloads, deadClicks } = api.autocapture;
  const here = () => cleanUrl(location.href);
  let ring: { x: number; y: number; t: number }[] = [];
  // Dead clicks: the last DOM change or scroll, compared with each click 2.5 s later.
  let lastChange = 0;
  const timers = new Set<ReturnType<typeof setTimeout>>();
  const mo =
    deadClicks && typeof MutationObserver !== "undefined"
      ? new MutationObserver(() => {
          lastChange = api.now();
        })
      : undefined;
  mo?.observe(document.documentElement, {
    childList: true,
    subtree: true,
    attributes: true,
    characterData: true,
  });
  const onScroll = () => {
    lastChange = api.now();
  };

  /** The app's own event: `data-ket-event="Name"` plus its `data-ket-prop-*` attributes. */
  const tagged = (el: Element) => {
    const t = el.closest(`[${EVENT_ATTR}]`);
    const name = t?.getAttribute(EVENT_ATTR);
    if (t && name && !name.startsWith("$") && !t.closest(NO_CAPTURE))
      api.capture(name, { ...tagProps(t), $current_url: here() });
  };

  const link = (el: Element) => {
    const a = el.closest("a[href]") as HTMLAnchorElement | null;
    if (!a || a.closest(NO_CAPTURE)) return;
    let u: URL;
    try {
      u = new URL(a.href, location.href);
    } catch {
      return;
    }
    if (!/^https?:$/.test(u.protocol)) return;
    const file = DOWNLOAD.exec(u.pathname);
    if (downloads && (file || a.hasAttribute("download")))
      api.capture("$file_download", {
        $href: cleanUrl(u.href),
        $file_name: a.getAttribute("download") || decodeSafe(u.pathname.split("/").pop() ?? ""),
        ...(file ? { $file_ext: file[1].toLowerCase() } : {}),
        $current_url: here(),
      });
    else if (outboundLinks && u.host !== location.host)
      api.capture("$outbound_click", {
        $href: cleanUrl(u.href),
        $link_domain: u.hostname,
        $current_url: here(),
      });
  };

  const onClick = (e: Event) => {
    const el = targetOf(e);
    if (!el) return;
    const hit = el.closest(CLICKABLE);
    if (clicks) tagged(el);
    if (outboundLinks || downloads) link(el);
    if (mo && hit && !hit.closest(NO_CAPTURE)) {
      const t = api.now();
      const at = location.href;
      const chain = elementsChain(hit);
      const timer = setTimeout(() => {
        timers.delete(timer);
        if (lastChange < t && location.href === at && !document.hidden)
          api.capture("$dead_click", { $elements_chain: chain, $current_url: here() });
      }, DEAD_MS);
      timers.add(timer);
    }
    if (clicks) {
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
    // detail 0: a keyboard or scripted click, which has no position (it reads as 0,0).
    if (rageClicks && (e as MouseEvent).detail !== 0) {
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
    const name = el.getAttribute("name");
    const action = el.getAttribute("action");
    const values = fieldValues(el);
    api.capture("$autocapture", {
      $event_type: "submit",
      $elements_chain: elementsChain(el),
      $form_fields: fieldNames(el),
      ...(name ? { $form_name: name } : {}),
      ...(action ? { $form_action: cleanUrl(action) } : {}),
      ...(Object.keys(values).length ? { $form_values: values } : {}),
      $current_url: here(),
    });
    if (el.hasAttribute(EVENT_ATTR)) tagged(el);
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
  if (clicks || rageClicks || outboundLinks || downloads || deadClicks) on.push(["click", onClick]);
  if (forms) on.push(["submit", onSubmit], ["change", onChange]);
  for (const [t, f] of on) document.addEventListener(t, f, opts);
  if (mo) window.addEventListener("scroll", onScroll, opts);
  return () => {
    for (const [t, f] of on) document.removeEventListener(t, f, opts);
    if (mo) window.removeEventListener("scroll", onScroll, opts);
    mo?.disconnect();
    for (const t of timers) clearTimeout(t);
    timers.clear();
  };
}
