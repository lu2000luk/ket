// <ket-consent-banner> (06 §5.3.5): the first layer (Accept all / Reject all with the same weight,
// Customize), the settings layer (one unticked switch per purpose), and a persistent "Privacy settings"
// re-open button. Shadow DOM, CSS variables, no framework.
import { lookCss, mergeLook } from "../look.ts";
import type { BannerConfig, ConsentMeta, ConsentState, Purpose } from "./types.ts";

/** What the banner needs from a Ket client: `ket.consent`. */
export interface ConsentLike {
  consent: {
    get(): ConsentState;
    set(update: Partial<Record<Purpose, boolean>>, meta?: ConsentMeta): void;
    readonly ready: Promise<void>;
    readonly needsPrompt: boolean;
    readonly banner: BannerConfig | null;
  };
}

export const TEXTS: Record<string, string> = {
  title: "Privacy choices",
  description:
    "We use cookies and similar technologies to understand and improve this site. Choose what you allow; you can change it at any time.",
  accept_all: "Accept all",
  reject_all: "Reject all",
  customize: "Customize",
  save: "Save choices",
  close: "Back",
  settings: "Privacy settings",
  analytics: "Analytics",
  analytics_description: "Measure how the site is used, so we can improve it.",
  marketing: "Marketing",
  marketing_description:
    "Measure campaigns and tailor ads (the sale or sharing of data under CCPA).",
  personalization: "Personalization",
  personalization_description: "Adapt content and features to how you use them.",
  replay: "Session replay",
  replay_description: "Record how pages are used, to find and fix problems.",
  ai_logging: "AI conversations",
  ai_logging_description: "Keep AI prompts and answers linked to you, to improve them.",
  privacy_policy: "Privacy policy",
  cookie_policy: "Cookie policy",
  imprint: "Imprint",
};

const DEFAULTS: Pick<BannerConfig, "layout" | "purposes"> = {
  layout: "bar",
  purposes: ["analytics", "marketing", "personalization"],
};

const esc = (s: string) =>
  s.replace(
    /[&<>"']/g,
    (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c] as string,
  );
const safeUrl = (u: string) => (/^https?:\/\//i.test(u) ? u : "");

/** Texts for `locale`: its own, its language's, the default locale's, then the built-in English. */
export function texts(cfg: Partial<BannerConfig>, locale: string): Record<string, string> {
  const t = cfg.texts ?? {};
  const lang = locale.split("-")[0];
  return { ...TEXTS, ...t[cfg.default_locale ?? "en"], ...t[lang], ...t[locale] };
}

const CSS = `
:host{--_bg:var(--ket-banner-bg,#fff);--_fg:var(--ket-banner-fg,#18181b);--_muted:var(--ket-banner-muted,#52525b);
--_border:var(--ket-banner-border,#e4e4e7);--_accent:var(--ket-banner-accent,#18181b);--_accent-fg:var(--ket-banner-accent-fg,#fff);
--_radius:var(--ket-banner-radius,12px);--_shadow:var(--ket-banner-shadow,0 8px 32px rgb(0 0 0/.12),0 1px 2px rgb(0 0 0/.06));
font:14px/1.5 var(--ket-banner-font,ui-sans-serif,system-ui,sans-serif);color:var(--_fg)}
@media (prefers-color-scheme:dark){:host{--_bg:var(--ket-banner-bg,#18181b);--_fg:var(--ket-banner-fg,#fafafa);
--_muted:var(--ket-banner-muted,#a1a1aa);--_border:var(--ket-banner-border,#3f3f46);--_accent:var(--ket-banner-accent,#fafafa);
--_accent-fg:var(--ket-banner-accent-fg,#18181b)}}
[hidden]{display:none!important}
.w{position:fixed;z-index:var(--ket-banner-z,2147483000);inset:auto 0 0 0;display:flex;justify-content:center;padding:16px;pointer-events:none}
.w.box{inset:auto auto 0 0;max-width:min(420px,100vw)}
.w.modal{inset:0;align-items:center;background:rgb(0 0 0/.4);pointer-events:auto}
.p{pointer-events:auto;box-sizing:border-box;width:100%;max-width:var(--ket-banner-max-width,960px);max-height:calc(100vh - 32px);overflow:auto;
background:var(--_bg);border:1px solid var(--_border);border-radius:var(--_radius);box-shadow:var(--_shadow);padding:20px;
animation:in .2s cubic-bezier(.23,1,.32,1)}
.modal .p{max-width:min(var(--ket-banner-max-width,520px),100%)}
@keyframes in{from{opacity:0;transform:translateY(8px)}}
h2{font-size:16px;line-height:1.3;margin:0 0 6px;font-weight:600}
p{margin:0;color:var(--_muted)}
.l{display:flex;flex-wrap:wrap;gap:4px 16px;margin-top:8px}
a{color:inherit;text-underline-offset:2px}
.a{display:flex;flex-wrap:wrap;gap:8px;margin-top:16px;justify-content:flex-end}
button{font:inherit;font-weight:500;cursor:pointer;border-radius:calc(var(--_radius) - 4px);padding:8px 16px;min-height:40px;
border:1px solid var(--_accent);background:var(--_accent);color:var(--_accent-fg);transition:transform .16s ease-out,opacity .16s ease-out}
button:active{transform:scale(.97)}
button.q{background:transparent;color:var(--_fg);border-color:var(--_border)}
button:focus-visible,a:focus-visible,input:focus-visible{outline:2px solid var(--_accent);outline-offset:2px}
fieldset{border:0;margin:16px 0 0;padding:0;display:grid;gap:12px}
legend{position:absolute;width:1px;height:1px;overflow:hidden;clip-path:inset(50%)}
label{display:flex;gap:16px;align-items:flex-start;justify-content:space-between;cursor:pointer}
label b{display:block;font-weight:500}
label small{display:block;color:var(--_muted);font-size:13px}
input{appearance:none;flex:none;width:36px;height:20px;margin:2px 0 0;border-radius:999px;background:var(--_border);position:relative;cursor:pointer;transition:background-color .16s ease-out}
input::after{content:"";position:absolute;top:2px;left:2px;width:16px;height:16px;border-radius:50%;background:#fff;transition:transform .16s ease-out}
input:checked{background:var(--_accent)}
input:checked::after{transform:translateX(16px);background:var(--_accent-fg)}
.s{position:fixed;z-index:var(--ket-banner-z,2147483000);left:16px;bottom:16px;padding:6px 12px;min-height:32px;font-size:13px;
background:var(--_bg);color:var(--_fg);border-color:var(--_border);box-shadow:var(--_shadow)}
@media (prefers-reduced-motion:reduce){.p{animation:none}button,input,input::after{transition:none}}
`;

/** 0 closed, 1 first layer, 2 settings layer. */
type Layer = 0 | 1 | 2;

export class KetConsentBanner extends HTMLElement {
  static observedAttributes = ["layout", "locale", "force", "settings-link"];

  #ket: ConsentLike | null = null;
  #config: Partial<BannerConfig> | null = null;
  #root: ShadowRoot;
  #layer: Layer = 0;
  /** The layer focus was last moved into, so a re-render does not steal focus. */
  #focused: Layer = 0;
  #back: Element | null = null;
  #onSettings = () => this.open(2);
  #onKey = (e: KeyboardEvent) => this.#key(e);

  constructor() {
    super();
    this.#root = this.attachShadow({ mode: "open" });
    this.#root.addEventListener("click", (e) => this.#click(e));
  }

  /** The Ket client (`init(...)`); without one the choice is only dispatched as `ket:consent`. */
  get ket() {
    return this.#ket;
  }
  set ket(v: ConsentLike | null) {
    this.#ket = v;
    if (this.isConnected) void this.refresh();
  }

  /** Overrides the env's banner config (from the bootstrap) field by field. */
  get config() {
    return this.#config;
  }
  set config(v: Partial<BannerConfig> | null) {
    this.#config = v;
    if (this.isConnected) this.#render();
  }

  connectedCallback() {
    // a property set before the element was defined is an own property: take it over
    for (const k of ["ket", "config"] as const) {
      if (Object.hasOwn(this, k)) {
        const v = (this as Record<string, unknown>)[k];
        Reflect.deleteProperty(this, k);
        (this as Record<string, unknown>)[k] = v;
      }
    }
    window.addEventListener("ket:consent-settings", this.#onSettings);
    this.addEventListener("keydown", this.#onKey);
    void this.refresh();
  }

  disconnectedCallback() {
    window.removeEventListener("ket:consent-settings", this.#onSettings);
    this.removeEventListener("keydown", this.#onKey);
  }

  attributeChangedCallback() {
    if (this.isConnected) this.#render();
  }

  /** Waits for the consent mode, then opens the first layer when the visitor has to be asked. */
  async refresh() {
    await this.ket?.consent.ready;
    const c = this.#cfg();
    const ask = this.ket ? this.ket.consent.needsPrompt : true;
    if (this.#layer === 0 && (this.hasAttribute("force") || (ask && c.show !== false)))
      this.#layer = 1;
    this.#render();
  }

  /** Opens a layer: 1 the first, 2 the settings (also on `ket.consent.showSettings()`). */
  open(layer: 1 | 2 = 1) {
    if (this.#layer === 0) this.#back = document.activeElement;
    this.#layer = layer;
    this.#render();
  }

  close() {
    this.#layer = 0;
    this.#render();
    if (this.#back instanceof HTMLElement && this.#back.isConnected) this.#back.focus();
    this.#back = null;
  }

  #cfg(): Partial<BannerConfig> {
    return { ...DEFAULTS, ...this.ket?.consent.banner, ...this.config };
  }

  #layout() {
    return this.getAttribute("layout") ?? this.#cfg().layout ?? "bar";
  }

  #locale() {
    return (
      this.getAttribute("locale") ?? (typeof navigator !== "undefined" ? navigator.language : "en")
    );
  }

  #render() {
    const c = this.#cfg();
    const t = texts(c, this.#locale());
    const layout = this.#layout();
    const modal = layout === "modal";
    const st = this.ket?.consent.get();
    const purposes = (c.purposes ?? DEFAULTS.purposes).filter((p) => p in TEXTS);
    const links = Object.entries(c.links ?? {})
      .map(([k, u]) => [k, safeUrl(String(u))])
      .filter(([k, u]) => u && t[k])
      .map(
        ([k, u]) =>
          `<a part="link" href="${esc(u)}" target="_blank" rel="noopener">${esc(t[k])}</a>`,
      )
      .join("");
    const switches = purposes
      .map(
        (p) =>
          `<label><span><b>${esc(t[p])}</b><small id="d-${p}">${esc(t[`${p}_description`] ?? "")}</small></span>` +
          `<input type="checkbox" role="switch" name="${p}" aria-describedby="d-${p}"${st?.[p] === "granted" ? " checked" : ""}></label>`,
      )
      .join("");
    const btn = (a: string, label: string, quiet = false) =>
      `<button part="button" type="button" data-a="${a}"${quiet ? ' class="q"' : ""}>${esc(label)}</button>`;
    const showLink =
      this.getAttribute("settings-link") !== "off" &&
      this.#layer === 0 &&
      !!this.ket &&
      !this.ket.consent.needsPrompt;

    // a re-render keeps the focused control focused
    let had: HTMLElement | null = null;
    try {
      had = this.#root.activeElement as HTMLElement | null;
    } catch {
      // some DOM shims throw when the focused node was removed
    }
    const name = had?.getAttribute("name");
    const keep = had?.id
      ? `#${had.id}`
      : had?.dataset.a
        ? `[data-a="${had.dataset.a}"]`
        : name
          ? `[name="${name}"]`
          : "";

    // the env's look under the code's; a scheme without colors still pins light or dark
    const look = mergeLook(this.ket?.consent.banner?.look, this.config?.look);
    const scheme = look.scheme ?? "auto";
    const lookStyle = lookCss(look, {
      sel: ":host",
      p: "ket-banner",
      scheme,
      accent: "#18181b",
      colors: scheme !== "auto",
      map: { border: "line" },
    });
    this.#root.innerHTML =
      `<style>${CSS}${lookStyle}</style>` +
      `<div class="w ${esc(layout)}"${this.#layer ? "" : " hidden"}>` +
      `<section class="p" part="panel" role="dialog" aria-modal="${modal}" aria-labelledby="t" aria-describedby="d">` +
      `<h2 id="t" tabindex="-1">${esc(this.#layer === 2 ? t.settings : t.title)}</h2>` +
      `<p id="d">${esc(t.description)}</p>` +
      (links ? `<nav class="l" aria-label="${esc(t.settings)}">${links}</nav>` : "") +
      (this.#layer === 2
        ? `<fieldset><legend>${esc(t.settings)}</legend>${switches}</fieldset>`
        : "") +
      // Reject and Accept share one style: neither is the "easy" choice (CNIL/EDPB/ICO guidance)
      `<div class="a">${
        this.#layer === 2
          ? btn("back", t.close, true) +
            btn("reject", t.reject_all) +
            btn("accept", t.accept_all) +
            btn("save", t.save)
          : btn("customize", t.customize, true) +
            btn("reject", t.reject_all) +
            btn("accept", t.accept_all)
      }</div></section></div>` +
      (showLink ? btn("settings", t.settings, true).replace("<button", '<button class="q s"') : "");

    // focus moves into a newly opened layer (its title, so a screen reader announces it), once
    if (this.#layer && this.#layer !== this.#focused)
      (this.#root.getElementById("t") as HTMLElement | null)?.focus();
    else if (keep) (this.#root.querySelector(keep) as HTMLElement | null)?.focus();
    this.#focused = this.#layer;
  }

  #click(e: Event) {
    const a = (e.target as Element | null)?.closest?.("button")?.getAttribute("data-a");
    if (!a) return;
    const all = (v: boolean) =>
      Object.fromEntries((this.#cfg().purposes ?? DEFAULTS.purposes).map((p) => [p, v])) as Partial<
        Record<Purpose, boolean>
      >;
    if (a === "customize" || a === "settings") return this.open(2);
    if (a === "back") return this.open(1);
    if (a === "accept") return this.#decide(all(true));
    if (a === "reject") return this.#decide(all(false));
    if (a === "save") {
      const picked: Partial<Record<Purpose, boolean>> = {};
      for (const i of this.#root.querySelectorAll<HTMLInputElement>("input[name]"))
        picked[i.name as Purpose] = i.checked;
      this.#decide(picked);
    }
  }

  #decide(update: Partial<Record<Purpose, boolean>>) {
    const bannerVersion = this.#cfg().version;
    if (this.ket)
      this.ket.consent.set(update, {
        source: "banner",
        ...(bannerVersion ? { bannerVersion } : {}),
      });
    // without a client the page handles the choice itself
    else
      window.dispatchEvent(
        new CustomEvent("ket:consent", {
          detail: Object.fromEntries(
            Object.entries(update).map(([p, v]) => [p, v ? "granted" : "denied"]),
          ),
        }),
      );
    this.close();
  }

  #key(e: KeyboardEvent) {
    if (!this.#layer) return;
    if (e.key === "Escape" && this.#layer === 2) {
      e.preventDefault();
      this.open(1);
      return;
    }
    if (e.key !== "Tab" || this.#layout() !== "modal") return;
    // the modal keeps focus inside until a choice is made
    const f = [...this.#root.querySelectorAll<HTMLElement>(".p button, .p a, .p input")];
    const at = f.indexOf(this.#root.activeElement as HTMLElement);
    const next = e.shiftKey ? (at <= 0 ? f.length - 1 : at - 1) : at === f.length - 1 ? 0 : at + 1;
    e.preventDefault();
    f[next]?.focus();
  }
}

/** Registers `<ket-consent-banner>` once. */
export function define(name = "ket-consent-banner") {
  if (typeof customElements !== "undefined" && !customElements.get(name))
    customElements.define(name, class extends KetConsentBanner {});
}

declare global {
  interface HTMLElementTagNameMap {
    "ket-consent-banner": KetConsentBanner;
  }
}
