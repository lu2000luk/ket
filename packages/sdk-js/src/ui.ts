// The UI loader (19 §7.1–§7.3), a lazy chunk: it holds the env's UI descriptors (`POST /f/v1/evaluate` with
// `include: ["ui"]`), and when a UI is needed preloads its static module graph with
// `<link rel="modulepreload" integrity crossorigin nonce>` (so SRI holds for every module the entry imports),
// `import()`s the entry, fetches its CSS and strings with `fetch(url, {integrity})` and mounts it through the
// item's own kit runtime (`__ket_mount`: Shadow DOM with constructed stylesheets) or, for `sandbox: "iframe"`, in
// Ket's frame page. Files are content-addressed and immutable, so each downloads once. Anything that fails to load,
// fails SRI, throws or misses the deadline shows the built-in UI instead (`fallback`) and reports `$ui_failed`.
import type { OpenOptions, WidgetOptions } from "@ket/ui/feedback";
import { derive, type Look } from "@ket/ui/look";
import type {
  Ket,
  KetCrash,
  KetPluginApi,
  KetUi,
  UiAction,
  UiDescriptor,
  UiHandle,
  UiModule,
  UiOptions,
  UiShowOptions,
} from "./types.ts";
import { timeoutSignal } from "./util.ts";

const PREVIEW = "ket_ui_preview";
type Files = { mod?: UiModule; css?: string; strings?: Record<string, string> };

const mq = (q: string) => typeof matchMedia === "function" && matchMedia(q).matches;
const tokens = (look: Look, dark: boolean) => {
  const t = derive(look, dark);
  return {
    surface: t.bg,
    fg: t.fg,
    muted: t.muted,
    border: t.border,
    line: t.line,
    accent: t.accent,
    accentFg: t["accent-fg"],
    error: t.error,
    backdrop: dark ? "rgb(0 0 0/.6)" : "rgb(0 0 0/.4)",
  };
};
/** The kit runtime's look input: both schemes derived from the env's three inputs (19 §13.3). */
export const uiLook = (l: Look | null | undefined) => {
  const look = l ?? {};
  return {
    light: tokens(look, false),
    dark: tokens(look, true),
    scheme: look.scheme ?? "auto",
    radius: look.radius ?? 12,
    font: look.font ?? "system-ui,sans-serif",
  };
};

type FbSubmit = {
  kind?: string;
  text?: string;
  message?: string;
  sentiment?: string;
  email?: string;
  screenshot?: Blob;
};

/**
 * 19 §3: a bound feedback widget or crash dialog of the UI Kit replaces the built-in one (`builtin`), which is its
 * fallback; its actions send through ket.feedback (the same envelope endpoint). Undefined when the slot is unbound.
 */
export async function openFeedback(
  u: KetUi,
  ket: Ket,
  op: OpenOptions,
  builtin: () => Promise<void>,
  last: KetCrash | undefined,
  wo: WidgetOptions | undefined,
): Promise<UiHandle | undefined> {
  const crash = op.mode === "crash";
  const slot = crash ? "crash_dialog" : "feedback_widget";
  await u.ready();
  if (!u.descriptor(slot)) return void (await builtin());
  const submit = (r: FbSubmit = {}) =>
    ket.feedback.send({
      message: r.text ?? r.message ?? "",
      kind: crash ? "bug" : (r.kind ?? op.kind),
      sentiment: r.sentiment ?? op.sentiment,
      email: r.email ?? op.email,
      screenshot: crash ? undefined : r.screenshot,
      links: op.links,
      metadata: op.metadata,
      source: op.source ?? (crash ? "crash_dialog" : "widget"),
    });
  const common = { title: op.title, subtitle: op.subtitle, email: op.email };
  // "Type: message" of the last crash
  const x = last?.exception?.at(-1);
  const summary = x ? `${x.type}: ${x.value}` : last?.message;
  return u.show(slot, {
    props: crash
      ? { ...common, crashId: op.links?.crashId ?? null, summary: summary ?? "" }
      : {
          ...common,
          config: await ket.feedback.config().catch(() => null),
          kind: op.kind,
          sentiment: op.sentiment,
          message: op.message,
        },
    actions: {
      submit,
      close: () => {},
      dismiss: () => {},
      ...(crash
        ? {}
        : {
            captureScreenshot: (o?: { mask?: string }) =>
              // through the widget chunk (it re-exports @ket/ui/feedback)
              import("./feedback-widget.ts").then((m) => m.captureScreenshot({ ...wo, ...o })),
          }),
    },
    closeOn: ["submit", "close", "dismiss"],
    fallback: builtin,
  });
}

function readPreview(): string | undefined {
  try {
    const p = new URL(location.href).searchParams.get(PREVIEW);
    if (p) sessionStorage.setItem(PREVIEW, p);
    return p ?? sessionStorage.getItem(PREVIEW) ?? undefined;
  } catch {
    return undefined;
  }
}

export function createUi(api: KetPluginApi): KetUi {
  const ket: Ket = api.ket;
  const o = api.options;
  const uo: UiOptions = typeof o.ui === "object" ? o.ui : {};
  const st = api.state();
  const base = `${st.host}/u/v1/${st.key}/`;
  let ds: Record<string, UiDescriptor> = {};
  let look: Look | null = null;
  const preview = typeof location !== "undefined" ? readPreview() : undefined;
  const files = new Map<string, Promise<unknown>>();
  const once = <T>(k: string, f: () => Promise<T>) => {
    let p = files.get(k) as Promise<T> | undefined;
    if (!p) {
      p = f();
      // a failed download may be retried by a later show
      p.catch(() => files.delete(k));
      files.set(k, p);
    }
    return p;
  };

  // a POST to the flag edge with the user's context (and the preview token) as `context`
  const edge = (path: string, body: Record<string, unknown>, ms: number) => {
    const s = api.state();
    return fetch(`${s.host}${path}`, {
      method: "POST",
      headers: {
        authorization: `Bearer ${s.key}`,
        "content-type": "application/json",
        ...(s.userToken && s.appUserId ? { "ket-user-token": s.userToken } : {}),
      },
      signal: timeoutSignal(ms),
      body: JSON.stringify({
        context: {
          user: { anonymousId: s.anonymousId, ...(s.appUserId ? { appId: s.appUserId } : {}) },
          ...(typeof navigator !== "undefined" ? { locale: navigator.language } : {}),
        },
        ...body,
        ...(preview ? { ui_preview: preview } : {}),
      }),
    });
  };

  // 19 §8: an item with `props: "script"` asks for its props when it is about to show; fail-open (static props)
  const scriptProps = (slot: string): Promise<Record<string, unknown> | undefined> =>
    edge("/f/v1/ui/props", { slot }, uo.propsTimeoutMs ?? 1500)
      .then((r) => (r.ok ? r.json() : undefined))
      .then(
        (j) => (j?.props && typeof j.props === "object" ? j.props : undefined),
        (e) => {
          api.log(`UI ${slot} props failed, using the static ones`, e);
          return undefined;
        },
      );

  async function load() {
    try {
      const res = await edge(
        "/f/v1/evaluate",
        { keys: [], exposures: "none", include: ["ui"] },
        10_000,
      );
      if (!res.ok) throw new Error(`HTTP ${res.status}`);
      const j = await res.json();
      ds = j.ui && typeof j.ui === "object" ? j.ui : {};
      look = j.ui_look ?? null;
    } catch (e) {
      api.log("UI descriptors failed to load", e);
    }
  }
  let readyP = load().then(start);

  const pick = (slot: string) => ds[slot] ?? ds[slot.split(":")[0]] ?? null;

  const preload = (file: string, sri: string | undefined) =>
    once(file, () =>
      uo.preload
        ? uo.preload(base + file, sri)
        : new Promise<void>((ok, no) => {
            const l = document.createElement("link");
            l.rel = "modulepreload";
            l.href = base + file;
            if (sri) l.integrity = sri;
            l.crossOrigin = "anonymous";
            if (o.nonce) l.nonce = o.nonce;
            l.onload = () => ok();
            l.onerror = () => no(new Error("sri"));
            document.head.append(l);
          }),
    );
  const text = (file: string, sri: string | undefined) =>
    once(file, async () => {
      const r = await fetch(base + file, { integrity: sri, mode: "cors" });
      if (!r.ok) throw new Error(`HTTP ${r.status}`);
      return r.text();
    }) as Promise<string>;

  // an iframe item's modules load in the frame only, never in this page
  async function fetchFiles(d: UiDescriptor): Promise<Files> {
    const inFrame = d.sandbox === "iframe";
    const [, css, str] = await Promise.all([
      inFrame || Promise.all(d.pre.map(([f, s]) => preload(f, s))),
      d.css ? text(d.css, d.sri.css ?? undefined) : undefined,
      d.str ? text(d.str[0], d.str[1]) : undefined,
    ]);
    const url = base + d.js;
    const mod = inFrame
      ? undefined
      : ((await (uo.importer ? uo.importer(url) : import(/* @vite-ignore */ url))) as UiModule);
    return { mod, css, strings: str ? JSON.parse(str) : undefined };
  }

  const prefetch = async (slot: string) => {
    const d = pick(slot);
    if (d)
      await Promise.all([
        ...d.pre.map(([f, s]) => preload(f, s)),
        d.css && text(d.css, d.sri.css ?? undefined),
      ]);
  };

  const ev = (d: UiDescriptor, slot: string) => ({
    $ui_id: d.id,
    $ui_version: d.v,
    $ui_variant: d.variant ?? "",
    $ui_slot: slot,
    $ui_kind: d.kind,
  });

  async function show(slot: string, so: UiShowOptions = {}): Promise<UiHandle> {
    await readyP;
    const d = so.descriptor ?? pick(slot);
    const fallback = async (): Promise<UiHandle> => {
      await so.fallback?.();
      return { custom: false, update() {}, close: async () => {} };
    };
    if (!d || typeof document === "undefined") return fallback();
    const t0 = Date.now();
    const quiet = !!d.preview;
    const emit = (n: string, p: Record<string, unknown> = {}) => {
      if (!quiet) api.capture(n, { ...ev(d, slot), ...p });
    };
    let mounted: { update(p: Record<string, unknown>): void; unmount(): Promise<void> } | undefined;
    const close = async () => {
      const m = mounted;
      mounted = undefined;
      await m?.unmount();
    };
    const closeOn = so.closeOn ?? ["dismiss", "close"];
    const actions: Record<string, UiAction> = {};
    for (const [n, fn] of Object.entries(so.actions ?? {}))
      actions[n] = async (...a) => {
        emit(n === "dismiss" || n === "close" ? "$ui_dismissed" : "$ui_action", { $ui_action: n });
        const r = await fn(...a);
        if (closeOn.includes(n)) await close();
        return r;
      };
    // script props load beside the files; the caller's (the kind's contract) win over both
    const extraP = d.props === "script" ? scriptProps(slot) : undefined;
    let base: Record<string, unknown> = { ...d.data };
    const env = {
      locale: d.locale ?? (typeof navigator !== "undefined" ? navigator.language : "en"),
      dir: d.dir ?? "ltr",
      scheme: mq("(prefers-color-scheme: dark)") ? "dark" : "light",
      reducedMotion: mq("(prefers-reduced-motion: reduce)"),
      device: innerWidth < 640 ? "mobile" : innerWidth < 1024 ? "tablet" : "desktop",
      platform: "web",
    };
    const track = (n: string, p?: Record<string, unknown>) =>
      quiet || ket.track(n, { ...p, $ui_id: d.id });
    let timer: ReturnType<typeof setTimeout> | undefined;
    let failed = false;
    const gone = new AbortController();
    try {
      await Promise.race([
        (async () => {
          const [f, extra] = await Promise.all([fetchFiles(d), extraP]);
          base = { ...base, ...extra };
          const props = { ...base, ...so.props };
          const common = {
            css: f.css,
            look: uiLook(look),
            strings: f.strings ?? {},
            env,
            modal: d.modal,
            motion: d.motion,
            id: d.id,
          };
          mounted =
            d.sandbox === "iframe"
              ? await frame(d, { ...common, props }, actions, track, gone.signal, so.target)
              : (f.mod?.__ket_mount?.(f.mod.default, {
                  ...common,
                  props,
                  actions,
                  track,
                  target: so.target,
                }) ?? missing());
          // mounted after the deadline: the built-in UI already shows
          if (failed) await close();
        })(),
        new Promise((_, no) => {
          timer = setTimeout(() => no(new Error("timeout")), uo.timeoutMs ?? 3000);
        }),
      ]);
    } catch (e) {
      failed = true;
      gone.abort();
      clearTimeout(timer);
      await close().catch(() => {});
      emit("$ui_failed", { $ui_reason: e instanceof Error ? e.message : String(e) });
      api.log(`UI ${slot} failed, showing the built-in one`, e);
      return fallback();
    }
    clearTimeout(timer);
    emit("$ui_shown", { $ui_load_ms: Date.now() - t0 });
    return {
      custom: true,
      update: (p) => mounted?.update({ ...base, ...p }),
      close,
    };
  }

  const missing = (): never => {
    throw new Error("no mount");
  };

  // `sandbox: "iframe"`: Ket's frame page mounts the item; actions come back as messages (origin "null": sandboxed)
  function frame(
    d: UiDescriptor,
    init: Record<string, unknown>,
    actions: Record<string, UiAction>,
    track: (n: string, p?: Record<string, unknown>) => unknown,
    gone: AbortSignal,
    target?: Element,
  ) {
    const el = document.createElement("iframe");
    el.setAttribute("sandbox", "allow-scripts allow-forms");
    el.setAttribute("title", d.kind);
    el.setAttribute("data-ket-ui", d.id);
    el.src = `${base}frame.html`;
    el.style.cssText =
      "position:fixed;inset:0;width:100%;height:100%;border:0;background:transparent;z-index:2147483000";
    // a non-modal item takes pointer events only over its own box (clip-path also clips hit testing); the page
    // stays usable around it. shortcut: one union box for all of the item's elements
    if (!d.modal) el.style.clipPath = "inset(100%)";
    return new Promise<{ update(p: Record<string, unknown>): void; unmount(): Promise<void> }>(
      (ok, no) => {
        const post = (m: unknown) => el.contentWindow?.postMessage(m, "*");
        const on = async (e: MessageEvent) => {
          const m = e.data;
          if (e.source !== el.contentWindow || !m) return;
          if (m.t === "ket-ui:ready")
            post({
              ...init,
              t: "ket-ui:init",
              base,
              pre: d.pre,
              js: d.js,
              props: JSON.parse(JSON.stringify(init.props ?? {})),
              actions: Object.keys(actions),
            });
          else if (m.t === "ket-ui:mounted")
            ok({
              update: (p) => post({ t: "ket-ui:update", props: JSON.parse(JSON.stringify(p)) }),
              unmount: async () => {
                removeEventListener("message", on);
                el.remove();
              },
            });
          else if (m.t === "ket-ui:box" && !d.modal) {
            const [x, y, w, h] = [m.x, m.y, m.w, m.h].map((n) => Math.max(0, Number(n) || 0));
            const r = Math.max(0, el.clientWidth - x - w);
            const b = Math.max(0, el.clientHeight - y - h);
            el.style.clipPath = w && h ? `inset(${y}px ${r}px ${b}px ${x}px)` : "inset(100%)";
          } else if (m.t === "ket-ui:failed") no(new Error(m.reason));
          else if (m.t === "ket-ui:track") track(String(m.name), m.props);
          else if (m.t === "ket-ui:action" && actions[m.name]) {
            try {
              post({
                t: "ket-ui:result",
                id: m.id,
                ok: true,
                value: await actions[m.name](...(m.args ?? [])),
              });
            } catch (err) {
              post({ t: "ket-ui:result", id: m.id, ok: false, error: String(err) });
            }
          }
        };
        // a frame that failed or missed the deadline leaves no layer over the page
        gone.addEventListener("abort", () => {
          removeEventListener("message", on);
          el.remove();
        });
        addEventListener("message", on);
        (target ?? document.body).append(el);
      },
    );
  }

  const consent = () => {
    const b = ket.consent.banner;
    const s = ket.consent.get();
    const meta = { source: "banner" as const, ...(b?.version ? { bannerVersion: b.version } : {}) };
    return show("consent_banner", {
      props: {
        purposes: (b?.purposes ?? []).map((k) => ({
          key: k,
          label: b?.texts?.[b.default_locale]?.[k] ?? k,
          required: false,
          granted: s[k] === "pending" ? null : s[k] === "granted",
        })),
        links: { policy: b?.links?.privacy_policy },
      },
      actions: {
        grantAll: () => ket.consent.grantAll(meta),
        denyAll: () => ket.consent.denyAll(meta),
        save: (granted: string[] | Record<string, unknown>) => {
          const on = Array.isArray(granted) ? granted : Object.keys(granted ?? {});
          ket.consent.set(
            Object.fromEntries((b?.purposes ?? []).map((k) => [k, on.includes(k)])),
            meta,
          );
        },
        openPreferences: () => ket.consent.showSettings(),
        dismiss: () => {},
      },
      closeOn: ["grantAll", "denyAll", "save"],
      fallback: async () => {
        await import("@ket/ui/consent-banner");
        const el = document.createElement("ket-consent-banner") as unknown as HTMLElement & {
          ket: Ket;
        };
        el.ket = ket;
        document.body.append(el);
      },
    });
  };

  // after the descriptors: `eager` slots (the banner: only when a decision is needed), and a preview link's UI
  async function start() {
    for (const [slot, d] of Object.entries(ds)) {
      if (d.prefetch === "eager" && slot !== "consent_banner") void prefetch(slot).catch(() => {});
      if (d.preview) pill(slot);
    }
    if (ds.consent_banner && uo.auto !== false && typeof document !== "undefined") {
      await ket.consent.ready;
      if (ket.consent.needsPrompt || ds.consent_banner.preview) void consent();
    }
  }

  // the preview link's pill (19 §13.6): Replay shows the UI again, Close ends the preview for this tab
  function pill(slot: string) {
    if (typeof document === "undefined" || typeof CSSStyleSheet !== "function") return;
    const host = document.createElement("div");
    const root = host.attachShadow({ mode: "open" });
    const css = new CSSStyleSheet();
    css.replaceSync(
      ":host{position:fixed;left:16px;bottom:16px;z-index:2147483001}div{display:flex;gap:4px;align-items:center;font:12px system-ui;background:#111;color:#fff;border-radius:999px;padding:4px 4px 4px 10px}button{font:inherit;color:inherit;background:#333;border:0;border-radius:999px;padding:4px 8px;cursor:pointer}",
    );
    root.adoptedStyleSheets = [css];
    const box = document.createElement("div");
    box.textContent = "Preview";
    let h: UiHandle | undefined;
    const btn = (label: string, fn: () => unknown) => {
      const b = document.createElement("button");
      b.textContent = label;
      b.onclick = () => void fn();
      box.append(b);
    };
    btn("Replay", async () => {
      await h?.close();
      h = slot === "consent_banner" ? await consent() : await show(slot);
    });
    btn("Close", async () => {
      await h?.close();
      try {
        sessionStorage.removeItem(PREVIEW);
      } catch {
        // storage blocked: the preview ends with the page
      }
      host.remove();
    });
    root.append(box);
    document.body.append(host);
  }

  return {
    ready: () => readyP,
    descriptor: (slot) => pick(slot),
    prefetch: async (slot) => {
      await readyP;
      await prefetch(slot);
    },
    eligible(slot) {
      void readyP.then(() => {
        const d = pick(slot);
        const go = () => void prefetch(slot).catch(() => {});
        if (d?.prefetch === "eager") go();
        else if (d?.prefetch === "idle") {
          if (typeof requestIdleCallback === "function") requestIdleCallback(go);
          else setTimeout(go, 1);
        }
      });
    },
    intent(el, slot) {
      const go = () => {
        off();
        void readyP.then(() => prefetch(slot)).catch(() => {});
      };
      const off = () => {
        el.removeEventListener("pointerenter", go);
        el.removeEventListener("focusin", go);
      };
      el.addEventListener("pointerenter", go);
      el.addEventListener("focusin", go);
      return off;
    },
    show,
    load: async (d) => (await fetchFiles(d)).mod,
    refresh: () => (readyP = load()),
  };
}
