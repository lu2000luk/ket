// In-app messages (05 §11.6), the lazy `@ket/js/in-app` chunk (≤ 15 KB gz): Ket decides eligibility (audience,
// caps, schedule) in `/f/v1/evaluate` (`include: ["messages"]`) and pushes changes on the flag stream (`message`
// events); this chunk checks each message's trigger locally (event, screen, URL glob or flag variant, plus the
// `where` KIR through the micro-evaluator) and renders it in a Shadow DOM host (no CSS leaks either way), or in the
// custom UI of the UI Kit bound to `in_app:<key>` / `in_app` (19 §8.5, with this renderer as its fallback): banner,
// modal and fullscreen (focus trap, Esc, focus restored), slide-in, tooltip (anchored to `content.anchor`), and
// kind `survey` through the shared survey renderer (`./surveys.ts`, `@ket/ui/survey`). Motion honors
// `prefers-reduced-motion`. Kind `custom`, and any message an `onMessage` callback returns false for, is the app's
// to render. Impressions, clicks and dismissals are `$message_shown`, `$message_clicked`, `$message_dismissed`.
import { matchWhere } from "./kir-lite.ts";
import type { InAppMessage, KetMessagesOptions, KetPluginApi } from "./types.ts";
import { storage, timeoutSignal } from "./util.ts";

export interface InAppDeps {
  listeners: Set<(m: InAppMessage) => boolean | void>;
  options: KetMessagesOptions;
  surveys(): Promise<typeof import("./surveys.ts")>;
}

export interface InApp {
  /** Resolves after the first eligibility fetch. */
  ready: Promise<void>;
  refresh(): Promise<void>;
  /** A `message` event of the flag stream. */
  streamed(d: Record<string, unknown>): void;
  /** The identity changed: forget what was served and fetch again. */
  reset(): void;
  show(key: string): Promise<boolean>;
  open(m: InAppMessage): Promise<boolean>;
  inbox(): Promise<InAppMessage[]>;
  /** The messages eligible now, after the first eligibility fetch. */
  eligible(): Promise<InAppMessage[]>;
  shown(id: string): void;
  clicked(id: string, button?: number): void;
  dismissed(id: string): void;
  destroy(): void;
}

type Button = { label: string; style?: string; action?: Record<string, unknown> };
type Content = {
  title?: string;
  body?: string;
  image?: string;
  image_alt?: string;
  buttons?: Button[];
  theme?: string;
  position?: string;
  anchor?: string;
  dismissible?: boolean;
};

/** An http(s) URL or a root-relative path: what Ket accepts for links and images (never `javascript:`). */
export const safeUrl = (u: unknown): u is string =>
  typeof u === "string" &&
  (/^https?:\/\//i.test(u) || (u[0] === "/" && u[1] !== "/" && u[1] !== "\\"));

const esc = (s: string) => s.replace(/[.+?^${}()|[\]\\]/g, "\\$&");

/** `*` matches any run of characters; the rest is literal. */
export const glob = (pattern: string, path: string) =>
  new RegExp(`^${pattern.split("*").map(esc).join(".*")}$`).test(path);

export function createInApp(api: KetPluginApi, d: InAppDeps): InApp {
  const eligible = new Map<string, InAppMessage>();
  /** Every message seen, so the app's own renderer can report on inbox entries too. */
  const known = new Map<string, InAppMessage>();
  /** Shown (or handed to the app) on this page; a new version from Ket may show again. */
  const done = new Map<string, number>();
  const queue: InAppMessage[] = [];
  const timers = new Set<ReturnType<typeof setTimeout>>();
  let current: { id: string; close(): void } | undefined;
  let screen: string | undefined;
  let gone = false;
  let gen = 0;

  // `dismissForever` dismissals are also kept on the device: without analytics consent Ket drops the
  // `$message_dismissed` event, so its server-side counter never changes (one key, last 100 user|id pairs)
  const ls = storage("localStorage");
  const LS_KEY = "ket_iam_dismissed";
  const who = (id: string) => {
    const st = api.state();
    return `${st.appUserId ?? st.anonymousId}|${id}`;
  };
  const gone4ever = (): string[] => {
    try {
      const v = JSON.parse(ls.get(LS_KEY) ?? "[]");
      return Array.isArray(v) ? v : [];
    } catch {
      return [];
    }
  };
  const forgotten = (id: string) => gone4ever().includes(who(id));

  const post = async (include: string[]) => {
    const st = api.state();
    const res = await fetch(`${st.host}/f/v1/evaluate`, {
      method: "POST",
      headers: {
        authorization: `Bearer ${st.key}`,
        "content-type": "application/json",
        ...(st.userToken && st.appUserId ? { "ket-user-token": st.userToken } : {}),
      },
      signal: timeoutSignal(10_000),
      body: JSON.stringify({
        context: {
          user: { anonymousId: st.anonymousId, ...(st.appUserId ? { appId: st.appUserId } : {}) },
          ...(api.options.appVersion ? { app: { version: api.options.appVersion } } : {}),
        },
        keys: [],
        exposures: "none",
        include,
      }),
    });
    if (!res.ok) throw new Error(`in-app messages: HTTP ${res.status}`);
    return res.json();
  };

  // 19 §8.5: a custom in-app UI bound to `in_app:<key>` (else `in_app`) replaces the built-in renderer
  const slot = (m: InAppMessage) => `in_app:${m.key}`;
  const put = (m: InAppMessage) => {
    if (typeof m?.id !== "string") return;
    // an eligible message's custom UI may prefetch (its `idle` mode)
    if (!eligible.has(m.id)) api.ket.ui.eligible(slot(m));
    eligible.set(m.id, m);
    known.set(m.id, m);
    if (done.has(m.id) && done.get(m.id) !== m.version) done.delete(m.id);
  };

  const refresh = async () => {
    const g = gen;
    const j = await post(["messages"]);
    if (g !== gen || gone) return;
    eligible.clear();
    for (const m of j.messages ?? []) put(m);
    check();
  };

  // ---- triggers -------------------------------------------------------------------------------------------
  const path = () => (typeof location === "undefined" ? "" : location.pathname);
  const tctx = (props: Record<string, unknown> = {}, event?: string) => ({
    ctx: {
      path: path(),
      ...(typeof location !== "undefined" ? { url: location.href } : {}),
      ...(screen ? { screen } : {}),
      ...(event ? { event } : {}),
      ...props,
    },
    device: typeof navigator !== "undefined" ? { locale: navigator.language } : {},
    app: api.options.appVersion ? { version: api.options.appVersion } : {},
  });
  const where = (m: InAppMessage, props?: Record<string, unknown>, event?: string) =>
    matchWhere(m.trigger?.where, m.trigger?.regex, tctx(props, event));

  /** Messages whose trigger is a state (URL, screen, flag variant) fire when it holds. */
  const check = () => {
    for (const m of eligible.values()) {
      const t = m.trigger ?? {};
      const hit =
        (t.url !== undefined && glob(t.url, path())) ||
        (t.screen !== undefined && t.screen === screen) ||
        (t.flag !== undefined && api.ket.flags.getAll()[t.flag]?.variant === t.variant);
      if (hit && where(m)) present(m);
    }
  };

  const offEvent = api.onEvent((e) => {
    if (gone || e.event.startsWith("$message_")) return;
    const props = (e.properties ?? {}) as Record<string, unknown>;
    if (e.event === "$screen" && typeof props.$screen_name === "string")
      screen = props.$screen_name;
    for (const m of eligible.values())
      if (m.trigger?.event === e.event && where(m, props, e.event)) present(m);
    if (e.event === "$pageview" || e.event === "$screen") check();
  });
  const offFlags = api.ket.flags.onChange("*", () => check());

  // ---- showing --------------------------------------------------------------------------------------------
  const props = (m: InAppMessage) => ({
    $message_id: m.id,
    $message_key: m.key,
    $message_kind: m.kind,
    ...(m.variant ? { $variant: m.variant } : {}),
    ...(m.inbox ? { $inbox: true } : {}),
  });
  const report = (event: string, id: string, extra: Record<string, unknown> = {}) => {
    const m = known.get(id);
    if (!m) return;
    if (event === "$message_dismissed" && m.dismissForever && !forgotten(id))
      ls.set(LS_KEY, JSON.stringify([...gone4ever(), who(id)].slice(-100)));
    api.capture(event, { ...props(m), ...extra });
  };

  // read through a call: TS keeps `current` narrowed across present()
  const showing = (): string | undefined => current?.id;

  const next = () => {
    current = undefined;
    const m = queue.shift();
    if (m) present(m);
  };

  /** Queues `m` (one message on screen at a time, highest priority next). */
  function present(m: InAppMessage, force = false) {
    if (
      gone ||
      (!force && (done.get(m.id) === m.version || forgotten(m.id))) ||
      current?.id === m.id
    )
      return;
    if (current) {
      if (!queue.some((q) => q.id === m.id)) queue.push(m);
      queue.sort((a, b) => b.priority - a.priority);
      return;
    }
    done.set(m.id, m.version);
    known.set(m.id, m);
    const t = setTimeout(() => {
      timers.delete(t);
      void display(m).then((ok) => ok || next(), next);
    }, m.delayMs ?? 0);
    timers.add(t);
    current = { id: m.id, close: () => clearTimeout(t) };
  }

  /** Renders `m` now; false when nothing was put on screen (the app renders it, or it cannot show). */
  async function display(m: InAppMessage): Promise<boolean> {
    let self = m.kind === "custom";
    for (const cb of d.listeners) {
      try {
        if (cb(m) === false) self = true;
      } catch (e) {
        api.log("onMessage threw", e);
      }
    }
    if (self || gone || typeof document === "undefined") return false;
    if (m.kind === "survey") {
      if (!m.surveyDef) return false;
      const s = await d.surveys();
      if (gone) return false;
      const h = s.show(api.ket, m.surveyDef, {
        ...d.options.survey,
        onClose(answered) {
          if (!answered) report("$message_dismissed", m.id);
          next();
        },
      });
      current = { id: m.id, close: h.destroy };
      report("$message_shown", m.id);
      return true;
    }
    const click = (i: number, b: Button) => {
      const a = b.action ?? {};
      if (a.type === "dismiss") report("$message_dismissed", m.id);
      else
        report("$message_clicked", m.id, {
          $button: i,
          ...(safeUrl(a.url) ? { $url: a.url } : {}),
        });
      if (a.type === "event" && typeof a.event === "string")
        api.ket.track(a.event, { $message_key: m.key });
      if (a.type === "url" && safeUrl(a.url)) {
        if (a.new_tab) window.open(a.url, "_blank", "noopener");
        else location.assign(a.url);
      }
    };
    const builtin = () => {
      const h = render(m, d.options, {
        click,
        dismiss: () => report("$message_dismissed", m.id),
        closed: next,
      });
      if (h) current = { id: m.id, close: h.close };
      return !!h;
    };
    const ui = api.ket.ui;
    await ui.ready();
    if (gone) return false;
    if (!ui.descriptor(slot(m))) {
      if (!builtin()) return false;
      report("$message_shown", m.id);
      return true;
    }
    // the custom UI: the same events and button actions as the built-in renderer; it is its fallback
    let shown = false;
    const buttons = ((m.content ?? {}) as Content).buttons ?? [];
    const h = await ui.show(slot(m), {
      props: {
        message: {
          id: m.id,
          key: m.key,
          kind: m.kind,
          content: m.content ?? {},
          ...(m.variant ? { variant: m.variant } : {}),
        },
      },
      actions: {
        click(i: number) {
          const b = buttons[i];
          if (b) click(i, b);
          next();
        },
        dismiss() {
          report("$message_dismissed", m.id);
          next();
        },
        track: (name: string, p?: Record<string, unknown>) =>
          api.ket.track(name, { ...p, $message_key: m.key }),
      },
      closeOn: ["click", "dismiss", "close"],
      fallback: () => {
        shown = builtin();
      },
    });
    if (gone) {
      await h.close();
      return false;
    }
    if (h.custom) {
      current = { id: m.id, close: () => void h.close() };
      shown = true;
    }
    if (shown) report("$message_shown", m.id);
    return shown;
  }

  const ready = refresh().catch((e) => api.log("in-app messages failed", e));

  return {
    ready,
    refresh,
    streamed(m) {
      if (typeof m.id !== "string") return;
      if (m.eligible === false) eligible.delete(m.id);
      else {
        put(m as unknown as InAppMessage);
        check();
      }
    },
    reset() {
      gen++;
      eligible.clear();
      done.clear();
      queue.length = 0;
      void refresh().catch((e) => api.log("in-app messages failed", e));
    },
    async show(key) {
      await ready;
      const m = [...eligible.values()].find((x) => x.key === key);
      if (!m || current) return false;
      present(m, true);
      return showing() === m.id;
    },
    async open(m) {
      if (current) return false;
      present(m, true);
      return showing() === m.id;
    },
    async inbox() {
      const j = await post(["inbox"]);
      const list = (j.inbox ?? []) as InAppMessage[];
      for (const m of list) known.set(m.id, m);
      return list;
    },
    eligible: async () => {
      await ready;
      return [...eligible.values()];
    },
    shown: (id) => report("$message_shown", id),
    clicked: (id, button) =>
      report("$message_clicked", id, button === undefined ? {} : { $button: button }),
    dismissed: (id) => report("$message_dismissed", id),
    destroy() {
      gone = true;
      offEvent();
      offFlags();
      for (const t of timers) clearTimeout(t);
      current?.close();
      current = undefined;
    },
  };
}

// ---- renderer -----------------------------------------------------------------------------------------------

const CSS = `
:host{all:initial;--ket-iam-bg:#fff;--ket-iam-fg:#111827;--ket-iam-muted:#4b5563;--ket-iam-line:#e5e7eb;
--ket-iam-accent:#1d4ed8;--ket-iam-accent-fg:#fff;--ket-iam-radius:10px;
--ket-iam-font:system-ui,-apple-system,"Segoe UI",Roboto,sans-serif;--ket-iam-z:2147483000}
:host([data-scheme=dark]){--ket-iam-bg:#111827;--ket-iam-fg:#f9fafb;--ket-iam-muted:#d1d5db;--ket-iam-line:#374151;
--ket-iam-accent:#93c5fd;--ket-iam-accent-fg:#111827}
@media (prefers-color-scheme:dark){:host([data-scheme=auto]){--ket-iam-bg:#111827;--ket-iam-fg:#f9fafb;
--ket-iam-muted:#d1d5db;--ket-iam-line:#374151;--ket-iam-accent:#93c5fd;--ket-iam-accent-fg:#111827}}
*{box-sizing:border-box;font:inherit;color:inherit}
.card{position:fixed;z-index:var(--ket-iam-z);font-family:var(--ket-iam-font);font-size:14px;line-height:1.45;
color:var(--ket-iam-fg);background:var(--ket-iam-bg);border:1px solid var(--ket-iam-line);
border-radius:var(--ket-iam-radius);padding:16px 18px;animation:in .18s cubic-bezier(.23,1,.32,1)}
.card:focus{outline:none}
.scrim{position:fixed;inset:0;z-index:var(--ket-iam-z);background:rgb(0 0 0/.45);animation:fade .18s ease-out}
.modal{top:50%;left:50%;transform:translate(-50%,-50%);width:min(calc(100vw - 32px),440px);
max-height:calc(100vh - 32px);overflow:auto;animation-name:pop}
.fullscreen{inset:0;border:0;border-radius:0;display:flex;flex-direction:column;align-items:center;
justify-content:center;text-align:center;overflow:auto;padding:48px 24px}
.fullscreen>*{max-width:560px}
.banner{left:0;right:0;top:0;border-width:0 0 1px;border-radius:0;display:flex;flex-wrap:wrap;align-items:center;
gap:4px 16px;padding:10px 48px 10px 16px}
.banner.bottom{top:auto;bottom:0;border-width:1px 0 0}
.banner .row{margin:0}
.slide_in{right:16px;bottom:16px;width:min(calc(100vw - 32px),360px)}
.slide_in.bottom-left{right:auto;left:16px}.slide_in.top-right{bottom:auto;top:16px}
.slide_in.top-left{bottom:auto;top:16px;right:auto;left:16px}
.tooltip{width:min(calc(100vw - 16px),320px)}
.modal,.slide_in,.tooltip{box-shadow:0 10px 32px rgb(0 0 0/.22)}
h2{margin:0 0 4px;padding-right:24px;font-size:16px;font-weight:600;line-height:1.35;overflow-wrap:anywhere}
.banner h2{margin:0;font-size:14px;padding:0}
p{margin:0;color:var(--ket-iam-muted);white-space:pre-line;overflow-wrap:anywhere}
img{display:block;max-width:100%;height:auto;border-radius:calc(var(--ket-iam-radius)*.6);margin:0 0 12px}
.row{display:flex;flex-wrap:wrap;gap:8px;margin-top:14px}
.fullscreen .row{justify-content:center}
button{cursor:pointer;border-radius:calc(var(--ket-iam-radius)*.6)}
.b{min-height:34px;padding:0 14px;border:1px solid var(--ket-iam-line);background:none;font-weight:500}
.b:hover{background:var(--ket-iam-line)}
.b.primary{background:var(--ket-iam-accent);border-color:var(--ket-iam-accent);color:var(--ket-iam-accent-fg)}
.b.primary:hover{filter:brightness(1.08)}
.x{position:absolute;top:6px;right:6px;width:28px;height:28px;padding:0;border:0;background:none;
color:var(--ket-iam-muted);font-size:18px;line-height:1}
.x:hover{color:var(--ket-iam-fg);background:var(--ket-iam-line)}
button:focus-visible{outline:2px solid var(--ket-iam-accent);outline-offset:2px}
@keyframes in{from{opacity:0;transform:translateY(8px)}}
@keyframes pop{from{opacity:0;transform:translate(-50%,-48%) scale(.98)}}
@keyframes fade{from{opacity:0}}
@media (prefers-reduced-motion:reduce){.card,.scrim{animation:none}}
`;

type Kid = Node | string | null | undefined | false;
function h(tag: string, attrs: Record<string, string | undefined> = {}, ...kids: Kid[]) {
  const el = document.createElement(tag);
  for (const [k, v] of Object.entries(attrs)) if (v !== undefined) el.setAttribute(k, v);
  for (const k of kids) if (k) el.append(k);
  return el;
}

let seq = 0;
const FOCUSABLE = "button,a[href],input,select,textarea,[tabindex]:not([tabindex='-1'])";

export interface RenderEvents {
  /** Button `i` was pressed (the renderer closes after). */
  click(i: number, b: Button): void;
  /** Closed with the close button or Esc. */
  dismiss(): void;
  /** Gone from the page, however it closed. */
  closed(): void;
}

/**
 * Renders message `m` (kinds banner, modal, slide_in, tooltip, fullscreen) in a Shadow DOM host; null when it cannot
 * show (another kind, or a tooltip whose anchor is not on the page). Text is set as text, never as HTML.
 */
export function render(
  m: InAppMessage,
  o: KetMessagesOptions,
  ev: RenderEvents,
): { close(): void } | null {
  const c = (m.content ?? {}) as Content;
  const kind = m.kind;
  if (!["banner", "modal", "slide_in", "tooltip", "fullscreen"].includes(kind)) return null;
  const anchor = kind === "tooltip" && c.anchor ? document.querySelector(c.anchor) : null;
  if (kind === "tooltip" && !anchor) return null;
  const modal = kind === "modal" || kind === "fullscreen";
  const dismissible = c.dismissible !== false;
  const uid = `kiam${++seq}`;

  const host = h("div", { "data-ket-in-app": m.key, "data-ket-no-capture": "" });
  host.dataset.scheme = c.theme ?? o.colorScheme ?? "auto";
  for (const [k, v] of Object.entries(o.theme ?? {})) host.style.setProperty(k, v);
  const root = host.attachShadow({ mode: "open" });
  const pos = kind === "banner" ? (c.position === "bottom" ? "bottom" : "top") : (c.position ?? "");
  const card = h("div", {
    class: `card ${kind} ${pos}`,
    role: kind === "banner" ? "region" : "dialog",
    "aria-modal": kind === "banner" ? undefined : String(modal),
    ...(c.title ? { "aria-labelledby": `${uid}-t` } : { "aria-label": c.body?.slice(0, 80) }),
    ...(c.title && c.body ? { "aria-describedby": `${uid}-b` } : {}),
    tabindex: "-1",
  });
  const prev = document.activeElement as HTMLElement | null;
  let closed = false;
  const close = () => {
    if (closed) return;
    closed = true;
    host.remove();
    removeEventListener("resize", place);
    if (modal && prev?.isConnected) prev.focus();
    ev.closed();
  };

  const buttons = (c.buttons ?? []).map((b, i) => {
    const el = h(
      "button",
      {
        type: "button",
        class: `b ${(b.style ?? (i ? "secondary" : "primary")) === "primary" ? "primary" : ""}`,
      },
      b.label,
    );
    el.addEventListener("click", () => {
      ev.click(i, b);
      close();
    });
    return el;
  });
  const x = dismissible
    ? h("button", { type: "button", class: "x", "aria-label": "Close" }, "×")
    : null;
  x?.addEventListener("click", () => {
    ev.dismiss();
    close();
  });
  card.append(
    ...[
      x,
      safeUrl(c.image) && h("img", { src: c.image, alt: c.image_alt ?? "" }),
      c.title && h("h2", { id: `${uid}-t` }, c.title),
      c.body && h("p", { id: `${uid}-b` }, c.body),
      buttons.length > 0 && h("div", { class: "row" }, ...buttons),
    ].filter((k): k is HTMLElement => !!k),
  );
  root.append(h("style", {}, CSS));
  if (modal && kind === "modal") root.append(h("div", { class: "scrim" }));
  root.append(card);

  card.addEventListener("keydown", (e) => {
    if (e.key === "Escape" && dismissible) {
      e.preventDefault();
      ev.dismiss();
      close();
    } else if (e.key === "Tab" && modal) {
      // focus trap: Tab cycles inside the dialog
      const f = [...root.querySelectorAll<HTMLElement>(FOCUSABLE)];
      const first = f[0];
      const last = f[f.length - 1];
      const at = root.activeElement;
      if (!first) e.preventDefault();
      else if (e.shiftKey && (at === first || at === card)) {
        e.preventDefault();
        last.focus();
      } else if (!e.shiftKey && at === last) {
        e.preventDefault();
        first.focus();
      }
    }
  });

  // shortcut: a tooltip is placed when shown and on resize, not while the page scrolls under it
  function place() {
    if (!anchor) return;
    const r = anchor.getBoundingClientRect();
    const w = Math.min(innerWidth - 16, 320);
    const below = r.bottom + 8 + card.offsetHeight <= innerHeight;
    card.style.left = `${Math.max(8, Math.min(r.left, innerWidth - w - 8))}px`;
    card.style.top = below
      ? `${r.bottom + 8}px`
      : `${Math.max(8, r.top - 8 - card.offsetHeight)}px`;
  }

  (o.container ?? document.body).append(host);
  if (anchor) {
    place();
    addEventListener("resize", place);
  }
  if (modal) ((root.querySelector(FOCUSABLE) as HTMLElement | null) ?? card).focus();
  return { close };
}
