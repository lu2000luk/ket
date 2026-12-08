// The framework-free feedback widget (06 §3.1): a Shadow DOM dialog with the fields the dashboard configured
// (kinds, sentiment options, email field, consent text, screenshots; fetched at open time, the built-in set when
// the fetch fails), a screenshot with preview and mark-up, and the crash report dialog mode. Keyboard: focus moves
// into the dialog and is trapped there, Esc closes, focus returns where it was. `@ket/js` (`ket.feedback.open`,
// `ket.showReportDialog`) and the React bindings use it.
import { defined, type Look, lookCss, lookStrings, mergeLook } from "../look.ts";
import { type Annotator, annotate } from "./annotate.ts";
import { kindLabel, type Strings, strings } from "./i18n.ts";
import type { ScreenshotOptions } from "./screenshot.ts";
import { CSS } from "./styles.ts";
import {
  DEFAULT_CONFIG,
  type FeedbackClient,
  type FeedbackConfig,
  FeedbackError,
  type FeedbackInput,
  type FeedbackLinks,
  type FeedbackResult,
  type SentimentOption,
} from "./types.ts";

export interface WidgetOptions extends ScreenshotOptions {
  /** A floating button that opens the widget (default none: call `open()`); its look also comes from `look.trigger`. */
  trigger?: boolean | Look["trigger"];
  /** Default `navigator.language`; bundles: en, de, fr, es, it. */
  locale?: string;
  strings?: Partial<Strings>;
  /** Subset or reorder of the configured kinds. */
  kinds?: string[];
  /** Subset or reorder of the configured sentiment option values (06 §3.6). */
  options?: string[];
  /** CSS variables set on the host, e.g. `{"--ket-fb-accent": "#047857"}` (win over `look`). */
  theme?: Record<string, string>;
  /** Default `look.scheme`, else "light"; "auto" follows `prefers-color-scheme`. */
  colorScheme?: "light" | "dark" | "auto";
  /**
   * The look (colors from accent, background and contrast; radius, font, z-index, trigger, texts by locale,
   * "Powered by"), over the env's look from the dashboard: code wins, field by field.
   */
  look?: Look;
  /** Where the host element goes (default `document.body`). */
  container?: HTMLElement;
  /** Takes the screenshot; default the bundled DOM capture (a lazy chunk). */
  capture?: (o: ScreenshotOptions) => Promise<Blob>;
  /** What the floating trigger does instead of `open()`: `@ket/js` shows a custom widget of the UI Kit (19 §3). */
  onTrigger?(): void;
  onSubmit?(result: FeedbackResult, input: FeedbackInput): void;
  onOpen?(): void;
  onClose?(): void;
}

export interface OpenOptions {
  kind?: string;
  sentiment?: string;
  message?: string;
  email?: string;
  links?: FeedbackLinks;
  metadata?: Record<string, unknown>;
  /** Default `widget` (`crash_dialog` in crash mode). */
  source?: string;
  title?: string;
  subtitle?: string;
  /** "crash": the crash report dialog (06 §3.1): its copy, kind `bug`, source `crash_dialog`. */
  mode?: "feedback" | "crash";
}

export interface FeedbackWidget {
  /** Shows the dialog (no-op while it is open); resolves once it is shown. */
  open(o?: OpenOptions): Promise<void>;
  close(): void;
  /** Closes and removes the host element. */
  destroy(): void;
  readonly isOpen: boolean;
  /** The floating trigger, when there is one (a custom widget prefetches on its hover). */
  readonly trigger?: HTMLElement;
}

const ICONS: Record<string, string> = {
  "thumbs-up": "👍",
  "thumbs-down": "👎",
  smile: "🙂",
  meh: "😐",
  frown: "🙁",
  heart: "❤️",
  star: "⭐",
};
/** A built-in icon name's emoji, an emoji as is, nothing for an unknown name. */
export const iconOf = (i?: string): string =>
  !i ? "" : (ICONS[i] ?? (/^[a-z0-9-]+$/.test(i) ? "" : i));

const EMAIL = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;
type Kid = Node | string | null | undefined | false;

function h<K extends keyof HTMLElementTagNameMap>(
  tag: K,
  attrs: Record<string, string | boolean | undefined | EventListener> = {},
  ...kids: Kid[]
): HTMLElementTagNameMap[K] {
  const el = document.createElement(tag);
  for (const [k, v] of Object.entries(attrs)) {
    if (typeof v === "function") el.addEventListener(k.slice(2), v);
    else if (v !== undefined && v !== false) el.setAttribute(k, v === true ? "" : v);
  }
  for (const k of kids) if (k) el.append(k);
  return el;
}

/** `pick` (when given and not empty after filtering) as a subset/reorder of `all`, else `all`. */
export function subset<T>(all: T[], pick: string[] | undefined, key: (t: T) => string): T[] {
  const out = (pick ?? []).flatMap((p) => all.filter((t) => key(t) === p));
  return out.length ? out : all;
}

/** How long the trigger (and a first dialog) waits for the env's look before showing in the built-in one. */
const SHOW_CAP_MS = 1500;

const defaultCapture = (o: ScreenshotOptions) =>
  import("./screenshot.ts").then((m) => m.captureScreenshot(o));

export function createFeedbackWidget(
  client: FeedbackClient,
  wo: WidgetOptions = {},
): FeedbackWidget {
  const loc = wo.locale ?? (typeof navigator === "undefined" ? "en" : navigator.language);
  let s = strings(loc, wo.strings);
  let lk: Look = {};
  const host = h("div", { "data-ket-feedback": true, "data-ket-no-capture": true });
  for (const [k, v] of Object.entries(wo.theme ?? {})) host.style.setProperty(k, v);
  const root = host.attachShadow({ mode: "open" });
  const lookStyle = h("style");
  root.append(h("style", {}, CSS), lookStyle);
  (wo.container ?? document.body).append(host);
  let trigger: HTMLButtonElement | undefined;
  /** Applies the env's look (from the config) under the code's. */
  const apply = (env?: Look | null) => {
    lk = mergeLook(env, wo.look);
    const scheme = wo.colorScheme ?? lk.scheme ?? "light";
    host.dataset.scheme = scheme;
    s = strings(loc, { ...(lookStrings(lk, loc) as Partial<Strings>), ...wo.strings });
    lookStyle.textContent = lookCss(lk, { sel: ":host([data-scheme])", p: "ket-fb", scheme });
    if (!trigger) return;
    const t = { ...lk.trigger, ...defined(typeof wo.trigger === "object" ? wo.trigger : {}) };
    const pos = t.position ?? "bottom-right";
    const label = t.label ?? s.trigger;
    const icon = iconOf(t.icon);
    trigger.className = `trigger ${t.size ?? "md"}${pos.endsWith("left") ? " left" : ""}${pos.startsWith("top") ? " top" : ""}`;
    trigger.replaceChildren(
      ...[icon && h("span", { "aria-hidden": "true" }, icon), label].filter(Boolean),
    );
    if (label) trigger.removeAttribute("aria-label");
    else trigger.setAttribute("aria-label", s.trigger);
  };
  apply();

  let backdrop: HTMLElement | undefined;
  let restore: HTMLElement | null = null;
  let annot: Annotator | undefined;
  let url: string | undefined;
  let gen = 0;
  let destroyed = false;
  let lastCfg: FeedbackConfig | undefined;

  if (wo.trigger) {
    // shown once the env's look is known (or could not be read), so it does not jump; a slow config
    // must not hide the button, so it shows after SHOW_CAP_MS anyway and takes the look when it arrives
    trigger = h("button", {
      type: "button",
      hidden: true,
      onclick: () => void (wo.onTrigger ? wo.onTrigger() : widget.open()),
    });
    root.append(trigger);
    apply();
    const show = (c?: FeedbackConfig) => {
      if (c) {
        lastCfg = c;
        apply(c.look);
      }
      if (trigger) trigger.hidden = false;
    };
    const cap = setTimeout(show, SHOW_CAP_MS);
    void client
      .config()
      .then(show, () => show())
      .finally(() => clearTimeout(cap));
  }

  const active = () => {
    try {
      return (root.activeElement ?? document.activeElement) as HTMLElement | null;
    } catch {
      return null; // some DOM shims throw while nothing is focused
    }
  };

  const focusables = (panel: HTMLElement) =>
    Array.from(
      panel.querySelectorAll<HTMLElement>("button,input,select,textarea,[tabindex]"),
    ).filter((el) => !el.hasAttribute("disabled") && el.tabIndex >= 0 && !el.closest("[hidden]"));

  const onKey = (panel: HTMLElement) => (e: KeyboardEvent) => {
    if (e.key === "Escape") {
      e.preventDefault();
      e.stopPropagation();
      if (annot) annot.cancel();
      else widget.close();
    } else if (e.key === "Tab") {
      const f = focusables(panel);
      if (!f.length) return;
      const cur = root.activeElement;
      const inside = !!cur && panel.contains(cur);
      if (e.shiftKey && (!inside || cur === f[0])) {
        e.preventDefault();
        f[f.length - 1].focus();
      } else if (!e.shiftKey && (!inside || cur === f[f.length - 1])) {
        e.preventDefault();
        f[0].focus();
      }
    }
  };

  const form = (panel: HTMLElement, cfg: FeedbackConfig, o: OpenOptions) => {
    const crash = o.mode === "crash";
    const kinds = subset(cfg.kinds, wo.kinds, (k) => k);
    const options = subset<SentimentOption>(cfg.sentimentOptions, wo.options, (x) => x.value);
    const kind0 =
      o.kind && kinds.includes(o.kind) ? o.kind : crash && kinds.includes("bug") ? "bug" : kinds[0];
    let shot: Blob | undefined;

    const kindSel = h(
      "select",
      { name: "kind", id: "kfb-kind" },
      ...kinds.map((k) => h("option", { value: k }, kindLabel(s, k))),
    );
    kindSel.value = kind0;
    const ta = h("textarea", {
      name: "message",
      id: "kfb-msg",
      required: true,
      maxlength: "10000",
      rows: "4",
      placeholder: s.placeholder,
    });
    ta.value = o.message ?? "";
    const email = cfg.emailField
      ? h("input", { type: "email", name: "email", id: "kfb-email", autocomplete: "email" })
      : undefined;
    if (email) email.value = o.email ?? "";
    const consent = cfg.consentText
      ? h("input", { type: "checkbox", name: "consent", required: true })
      : undefined;
    const err = h("p", { class: "err", role: "alert" });
    const img = h("img", { alt: s.preview });
    const annotBtn = h("button", { type: "button" }, s.annotate);
    const shotBox = h(
      "div",
      { class: "shot", hidden: true },
      img,
      h(
        "div",
        { class: "row" },
        annotBtn,
        h("button", { type: "button", onclick: () => setShot(undefined) }, s.remove),
      ),
    );
    const shotChk = cfg.screenshots
      ? h("input", { type: "checkbox", name: "screenshot" })
      : undefined;
    const status = h("p", { role: "status", class: "status" });
    const submit = h("button", { type: "submit", class: "primary" }, s.send);

    const setShot = (b: Blob | undefined) => {
      shot = b;
      if (url) URL.revokeObjectURL(url);
      url = b ? URL.createObjectURL(b) : undefined;
      if (url) img.src = url;
      else img.removeAttribute("src");
      shotBox.hidden = !b;
      if (shotChk) shotChk.checked = !!b;
    };
    const fail = (msg: string, field?: HTMLElement) => {
      err.textContent = msg;
      for (const el of [ta, email, consent]) el?.removeAttribute("aria-invalid");
      if (field) {
        field.setAttribute("aria-invalid", "true");
        field.focus();
      }
    };

    shotChk?.addEventListener("change", async () => {
      if (!shotChk.checked) return setShot(undefined);
      shotChk.disabled = true;
      status.textContent = s.taking;
      try {
        const b = await (wo.capture ?? defaultCapture)(wo);
        if (!el.isConnected) return; // closed during the capture: no object URL to leak
        setShot(b);
        err.textContent = "";
      } catch {
        setShot(undefined);
        fail(s.shotFailed);
      } finally {
        shotChk.disabled = false;
        status.textContent = "";
      }
    });

    annotBtn.addEventListener("click", async () => {
      if (!shot) return;
      el.hidden = true;
      annot = annotate(panel, shot, s);
      const b = await annot.result;
      annot = undefined;
      el.hidden = false;
      if (b) setShot(b);
      annotBtn.focus();
    });

    const el = h(
      "form",
      { novalidate: true },
      h("h2", { id: "kfb-t" }, o.title ?? (crash ? s.crashTitle : s.title)),
      h("p", { id: "kfb-d" }, o.subtitle ?? (crash ? s.crashSubtitle : s.subtitle)),
      kinds.length > 1 &&
        h("label", { for: "kfb-kind" }, h("span", { class: "lbl" }, s.kind), kindSel),
      options.length > 0 &&
        h(
          "fieldset",
          {},
          h("legend", {}, s.sentiment),
          h(
            "div",
            { class: "opts" },
            ...options.map((x) => {
              const r = h("input", { type: "radio", name: "sentiment", value: x.value });
              r.checked = x.value === o.sentiment;
              const icon = iconOf(x.icon);
              return h("label", {}, r, icon && h("span", { "aria-hidden": "true" }, icon), x.label);
            }),
          ),
        ),
      h("label", { for: "kfb-msg" }, h("span", { class: "lbl" }, s.message), ta),
      email && h("label", { for: "kfb-email" }, h("span", { class: "lbl" }, s.email), email),
      shotChk && h("label", { class: "check" }, shotChk, h("span", {}, s.screenshot)),
      shotBox,
      consent && h("label", { class: "check" }, consent, h("span", {}, cfg.consentText ?? "")),
      status,
      err,
      h(
        "div",
        { class: "actions" },
        h("button", { type: "button", onclick: () => widget.close() }, s.cancel),
        submit,
      ),
      lk.branding !== false && h("p", { class: "by" }, s.by),
    );

    el.addEventListener("submit", async (e) => {
      e.preventDefault();
      if (submit.disabled) return;
      const message = ta.value.trim();
      const mail = email?.value.trim();
      if (!message) return fail(s.needMessage, ta);
      if (mail && !EMAIL.test(mail)) return fail(s.badEmail, email);
      if (consent && !consent.checked) return fail(s.needConsent, consent);
      fail("");
      const picked = el.querySelector<HTMLInputElement>("input[name=sentiment]:checked")?.value;
      const input: FeedbackInput = {
        message,
        kind: kindSel.value || kind0,
        source: o.source ?? (crash ? "crash_dialog" : "widget"),
        ...(picked ? { sentiment: picked } : {}),
        ...(mail ? { email: mail } : {}),
        ...(shot ? { screenshot: shot } : {}),
        ...(o.links ? { links: o.links } : {}),
        ...(o.metadata ? { metadata: o.metadata } : {}),
      };
      submit.disabled = true;
      submit.textContent = s.sending;
      el.setAttribute("aria-busy", "true");
      try {
        const r = await client.send(input);
        const close = h(
          "button",
          { type: "button", class: "primary", onclick: () => widget.close() },
          s.close,
        );
        panel.replaceChildren(
          h(
            "div",
            { role: "status" },
            h("h2", { id: "kfb-t" }, s.thanks),
            h("div", { class: "actions" }, close),
          ),
        );
        close.focus();
        wo.onSubmit?.(r, input);
      } catch (x) {
        fail(x instanceof FeedbackError && x.status === 429 ? s.rateLimited : s.failed);
        submit.disabled = false;
        submit.textContent = s.send;
        el.removeAttribute("aria-busy");
      }
    });
    return { el, first: ta };
  };

  const widget: FeedbackWidget = {
    async open(o = {}) {
      if (backdrop || destroyed) return;
      const g = ++gen;
      restore = active();
      const panel = h(
        "div",
        {
          class: "panel",
          role: "dialog",
          "aria-modal": "true",
          "aria-labelledby": "kfb-t",
          "aria-describedby": "kfb-d",
        },
        h("h2", { id: "kfb-t" }, s.loading),
      );
      panel.addEventListener("keydown", onKey(panel));
      backdrop = h("div", { class: "backdrop" }, panel);
      root.append(backdrop);
      panel.tabIndex = -1;
      panel.focus();
      // before the first config the look is unknown: keep the loading panel invisible a moment, not in the built-in look
      const bd = backdrop;
      const reveal = () => {
        bd.style.visibility = "";
      };
      if (!lastCfg) bd.style.visibility = "hidden";
      const cap = setTimeout(() => {
        reveal();
        panel.focus();
      }, SHOW_CAP_MS);
      // The last good config beats the built-in one: a 429 must not drop a required consent box.
      const cfg = await client.config().then(
        (c) => (lastCfg = c),
        () => lastCfg ?? DEFAULT_CONFIG,
      );
      clearTimeout(cap);
      if (g !== gen || !backdrop) return;
      apply(cfg.look);
      reveal();
      const f = form(panel, cfg, o);
      panel.replaceChildren(f.el);
      f.first.focus();
      wo.onOpen?.();
    },
    close() {
      gen++;
      if (!backdrop) return;
      annot?.cancel();
      annot = undefined;
      backdrop.remove();
      backdrop = undefined;
      if (url) URL.revokeObjectURL(url);
      url = undefined;
      restore?.focus?.();
      restore = null;
      wo.onClose?.();
    },
    destroy() {
      widget.close();
      destroyed = true;
      host.remove();
    },
    get isOpen() {
      return !!backdrop;
    },
    get trigger() {
      return trigger;
    },
  };
  return widget;
}
