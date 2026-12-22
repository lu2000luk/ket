// The data request form in a customer's page (14 §16.2): inline or as a dialog, in a shadow root, with the HTML and CSS
// the server makes for the hosted page (`<form>.json?html=1`), so both look, read and check the same. Styles are
// adopted style sheets: a page CSP needs only `connect-src` (and `img-src` for a logo) for the Ket install.
import { type Look, lookCss } from "../look.ts";
import { busy, check, type Errors, isBusy, show, watch } from "./check.ts";
import { widgetCss } from "./styles.ts";
import type { DataRequestOptions, DataRequestResult, DataRequestWidget } from "./types.ts";

interface Definition {
  version: number;
  locale: string;
  strings: Record<string, string>;
  theme: Look;
  captcha: { mode: string; endpoint: string; script: string } | null;
  user_token: "off" | "optional" | "required";
  html: { form: string; css: string; success: string; dir: string };
}
interface Problem {
  title?: string;
  details?: { fields?: Errors; reason?: string; form_token?: string; html?: string };
}

// the page is the server's: its values are escaped there
let policy: { createHTML(s: string): string } | undefined;
const trusted = (html: string): string => {
  type Factory = { createPolicy(n: string, p: { createHTML(s: string): string }): typeof policy };
  const tt = (globalThis as { trustedTypes?: Factory }).trustedTypes;
  policy ??= tt?.createPolicy("ket-dsr", { createHTML: (s) => s }) ?? { createHTML: (s) => s };
  return policy.createHTML(html);
};

function el<K extends keyof HTMLElementTagNameMap>(
  tag: K,
  props: Record<string, unknown> = {},
  ...children: (Node | string)[]
): HTMLElementTagNameMap[K] {
  const e = document.createElement(tag);
  for (const [k, v] of Object.entries(props))
    if (k in e) (e as Record<string, unknown>)[k] = v;
    else e.setAttribute(k, String(v));
  e.append(...children);
  return e;
}

const parsed = (run: () => void) =>
  document.addEventListener("DOMContentLoaded", run, { once: true });

const only = (e: Element | string) => (typeof e === "string" ? document.querySelector(e) : e);

/** Puts the data request form at `options.url` into `container`, or into a dialog that `trigger` or `open()` opens. */
export function createDataRequestForm(options: DataRequestOptions): DataRequestWidget {
  const url = options.url.replace(/[?#].*$/, "").replace(/\/$/, "");
  const host = el("div", { "data-ket-dsr": "" });
  const root = host.attachShadow({ mode: "open" });
  const body = el("div", { className: "dsr", tabIndex: -1 });
  const container = options.container ? only(options.container) : null;
  if (options.container && !container)
    throw new Error(`data request form: nothing matches the container ${options.container}`);
  const dialog = container ? null : el("dialog", { "aria-labelledby": "title" });
  let def: Definition | undefined;
  // what the dialog shows when it opens again: the form as it was left, or a new one after a request was sent
  let done = false;
  let gone = false;
  let opener: Element | null = null;

  const style = (css: string) => {
    const text = widgetCss + css;
    if ("adoptedStyleSheets" in root && "replaceSync" in CSSStyleSheet.prototype) {
      const sheet = new CSSStyleSheet();
      sheet.replaceSync(text);
      root.adoptedStyleSheets = [sheet];
    } else {
      root.querySelector("style")?.remove();
      root.prepend(el("style", { textContent: text }));
    }
  };

  const view = (...nodes: Node[]) => {
    body.replaceChildren(...nodes);
    if (dialog) {
      const x = el("button", { type: "button", className: "x", textContent: "×" });
      x.setAttribute("aria-label", def?.strings.close ?? "Close");
      x.addEventListener("click", close);
      body.append(x);
    }
  };
  const focus = () => body.focus({ preventScroll: container !== null });
  const title = () =>
    el("h2", { className: "title", id: "title", textContent: def?.strings.title ?? "" });
  const html = (s: string, className: string) => {
    const e = el("div", { className });
    e.innerHTML = trusted(s);
    return e;
  };
  const s = (key: string) => def?.strings[key] ?? "";

  const token = async () =>
    typeof options.userToken === "function" ? await options.userToken() : options.userToken;

  const call = (path: string, data: FormData) =>
    fetch(url + path, {
      method: "POST",
      body: data,
      headers: { accept: "application/json" },
      credentials: "omit",
    });
  const json = async (r: Response) => (await r.json().catch(() => ({}))) as Problem;

  /**
   * Loads the form; `kept` is what was typed into the one before, `errors` what to say above it, `issued` the token the
   * server gave for it, which counts the time that form was open.
   */
  async function load(kept?: FormData, errors?: Errors, issued?: string) {
    body.setAttribute("aria-busy", "true");
    if (!kept) view(el("div", { className: "wait" }));
    try {
      const user = await token();
      const q = new URLSearchParams({ html: "1" });
      const lang = options.locale || document.documentElement.lang;
      if (lang) q.set("lang", lang);
      if (user) q.set("user", "1");
      const r = await fetch(`${url}.json?${q}`, { credentials: "omit" });
      if (gone) return;
      if (r.status === 410) {
        style("");
        const p = await json(r);
        view(html(p.details?.html ?? "", "md"));
        return;
      }
      if (!r.ok) throw new Error(`${r.status}`);
      def = (await r.json()) as Definition;
      if (gone) return;
      const look = { ...def.theme, ...options.look };
      style(
        def.html.css +
          (options.look
            ? lookCss(look, {
                sel: ":host",
                p: "ket-dsr",
                scheme: look.scheme ?? "auto",
                colors: true,
              })
            : ""),
      );
      body.dir = def.html.dir;
      body.lang = def.locale;
      if (def.user_token === "required" && !user) {
        view(title(), el("p", { className: "md", textContent: s("sign_in") }));
        return;
      }
      view(html(def.html.form, ""));
      const form = body.querySelector("form") as HTMLFormElement;
      const set = (name: string, value: string | null) => {
        const c = form.elements.namedItem(name) as HTMLInputElement | null;
        if (c && value) c.value = value;
      };
      set("form_token", issued ?? r.headers.get("ket-form-token"));
      set("jurisdiction", r.headers.get("ket-form-jurisdiction"));
      if (options.type) set("type", options.type);
      if (kept) restore(form, kept);
      watch(form);
      form.addEventListener("submit", (e) => {
        e.preventDefault();
        void send(form);
      });
      if (def.captcha?.mode === "always") captcha(form);
      if (errors) show(form, errors);
    } catch {
      if (!gone) failed();
    } finally {
      body.removeAttribute("aria-busy");
    }
  }

  // nothing of the form is there yet, not even its texts
  function failed() {
    style("");
    const retry = el("button", {
      type: "button",
      className: "btn ghost",
      textContent: "Try again",
    });
    retry.addEventListener("click", () => void load());
    const page = el("a", { href: url, target: "_blank", rel: "noopener" }, "Open the form");
    view(
      el("p", { className: "md", role: "alert" }, "The form could not be loaded."),
      el("div", { className: "actions mt" }, retry, page),
    );
  }

  let solved = "";
  function captcha(form: HTMLFormElement) {
    const c = def?.captcha;
    const box = form.querySelector<HTMLElement>("#f-captcha");
    if (!c || !box) return;
    solved = "";
    box.hidden = false;
    box.addEventListener("solve", (e) => {
      solved = (e as CustomEvent<{ token?: string }>).detail?.token ?? "";
    });
    if (!document.querySelector(`script[src="${c.script}"]`))
      document.head.append(el("script", { src: c.script, async: true }));
  }

  async function send(form: HTMLFormElement) {
    if (isBusy(form)) return;
    const wrong = check(form);
    if (Object.keys(wrong).length) return show(form, wrong);
    busy(form, true);
    const data = new FormData(form);
    data.set("source", "widget");
    if (solved) data.set("captcha_token", solved);
    try {
      const user = await token();
      if (user) data.set("user_token", user);
      const r = await call("/submit", data);
      if (gone) return;
      if (r.ok) {
        const a = (await r.json()) as DataRequestResult & {
          verify: "link" | "code" | null;
          status_url: string | null;
        };
        done = true;
        options.onSubmit?.({ status: a.status, submission: a.submission });
        if (a.verify) confirm(a.submission, a.verify === "code");
        else success(a.status_url);
        return;
      }
      const p = await json(r);
      busy(form, false);
      const reason = p.details?.reason ?? "";
      if (p.details?.fields) show(form, p.details.fields);
      else if (r.status === 410) view(html(p.details?.html ?? "", "md"));
      else if (r.status === 401)
        view(title(), el("p", { className: "md", role: "alert", textContent: s("sign_in") }));
      // open for a day, or published again meanwhile: the new form with what was typed
      else if (reason === "form_token")
        await load(data, { form: "form_token" }, p.details?.form_token);
      else if (reason.startsWith("captcha")) {
        captcha(form);
        show(form, { captcha: "captcha" });
      } else show(form, { form: r.status === 429 ? "rate_limited" : "unavailable" });
    } catch {
      busy(form, false);
      show(form, { form: "unavailable" });
    }
  }

  function success(status: string | null) {
    const parts = [title(), html(def?.html.success ?? "", "note md mt")];
    if (status)
      parts.push(
        el(
          "p",
          { className: "mt" },
          el("a", { href: status, target: "_blank", rel: "noopener" }, s("follow")),
        ),
      );
    view(...parts);
    focus();
  }

  /** The email is on its way: the code to type, or only a way to get it again. */
  function confirm(submission: string, code: boolean) {
    const data = (more: Record<string, string> = {}) => {
      const d = new FormData();
      for (const [k, v] of Object.entries({ submission, ...more })) d.set(k, v);
      return d;
    };
    const again = el("button", {
      type: "button",
      className: "btn ghost",
      textContent: s("resend"),
    });
    const said = el("p", { className: "hint", role: "status" });
    again.addEventListener("click", async () => {
      if (isBusy(body)) return;
      again.setAttribute("aria-disabled", "true");
      const ok = await call("/resend", data()).then(
        (r) => r.ok,
        () => false,
      );
      again.removeAttribute("aria-disabled");
      said.textContent = s(ok ? "resent" : "error.unavailable");
    });
    if (!code) {
      view(
        title(),
        el("p", { className: "note mt", textContent: s("check_email") }),
        el("div", { className: "actions mt" }, again, said),
      );
      return focus();
    }
    const input = el("input", { className: "code", id: "i-code", name: "code", maxLength: 12 });
    input.setAttribute("inputmode", "numeric");
    input.setAttribute("autocomplete", "one-time-code");
    const box = el(
      "div",
      { className: "field", id: "f-code" },
      el("label", { htmlFor: "i-code", textContent: s("code") }),
      input,
    );
    const form = el(
      "form",
      { noValidate: true },
      el("div", { className: "summary", tabIndex: -1, role: "alert" }),
      box,
      el(
        "div",
        { className: "actions" },
        el("button", { className: "btn", textContent: s("confirm") }),
        again,
      ),
      said,
    );
    form.dataset.strings = JSON.stringify(def?.strings);
    watch(form);
    form.addEventListener("submit", async (e) => {
      e.preventDefault();
      if (isBusy(form)) return;
      if (!input.value.trim()) return show(form, { code: "required" });
      busy(form, true);
      try {
        const r = await call("/verify", data({ code: input.value }));
        if (r.ok) return success(((await r.json()) as { status_url: string }).status_url);
        show(form, { code: r.status === 400 ? "code" : "unavailable" });
      } catch {
        show(form, { form: "unavailable" });
      }
      busy(form, false);
    });
    view(title(), el("p", { className: "md intro", textContent: s("check_email") }), form);
    input.focus();
  }

  function open() {
    if (!dialog || dialog.open || gone) return;
    if (!document.body) return parsed(open);
    opener = document.activeElement;
    dialog.showModal();
    if (!def || done) {
      done = false;
      void load();
    }
    options.onOpen?.();
  }
  function close() {
    dialog?.close();
  }

  const onClick = (e: MouseEvent) => {
    const t = options.trigger;
    const at = e.target instanceof Element ? e.target : null;
    const hit = typeof t === "string" ? at?.closest(t) : t instanceof Element && t.contains(at);
    // a link to the hosted page still opens in a new tab when asked to
    if (!hit || e.defaultPrevented || e.metaKey || e.ctrlKey || e.shiftKey) return;
    e.preventDefault();
    open();
  };

  root.append(dialog ?? body);
  style("");
  if (dialog) {
    host.dataset.dialog = "";
    dialog.append(body);
    dialog.addEventListener("close", () => {
      if (opener instanceof HTMLElement) opener.focus();
      options.onClose?.();
    });
    // a click beside the dialog closes it unless something was typed
    dialog.addEventListener("pointerdown", (e) => {
      if (e.target !== dialog || dirty(body.querySelector("form"))) return;
      const b = dialog.getBoundingClientRect();
      if (e.clientX < b.left || e.clientX > b.right || e.clientY < b.top || e.clientY > b.bottom)
        close();
    });
    // a cached async script in <head> can run before <body> is there
    const mount = () => gone || document.body.append(host);
    if (document.body) mount();
    else parsed(mount);
    if (options.trigger) document.addEventListener("click", onClick);
  } else {
    container?.append(host);
    void load();
  }

  return {
    open,
    close,
    destroy() {
      gone = true;
      document.removeEventListener("click", onClick);
      dialog?.close();
      host.remove();
    },
  };
}

const dirty = (form: HTMLFormElement | null) =>
  form !== null &&
  [...form.querySelectorAll<HTMLInputElement | HTMLTextAreaElement>("input,textarea")].some((c) =>
    c instanceof HTMLInputElement && (c.type === "radio" || c.type === "checkbox")
      ? c.checked !== c.defaultChecked
      : c.type !== "hidden" && c.value !== c.defaultValue,
  );

/** What was typed into the form before, by field name; files cannot be put back. */
function restore(form: HTMLFormElement, data: FormData) {
  for (const c of form.querySelectorAll<HTMLInputElement>("input,select,textarea")) {
    if (c.type === "file" || c.type === "hidden") continue;
    const kept = data.getAll(c.name).filter((v) => typeof v === "string");
    if (c.type === "radio" || c.type === "checkbox") c.checked = kept.includes(c.value);
    else if (kept[0] !== undefined) c.value = kept[0];
  }
}
