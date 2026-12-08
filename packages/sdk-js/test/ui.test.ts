// Custom UIs (19 §7, roadmap #375): the kit runtime (mount, binder, look, focus trap) and the SDK's lazy loader
// (descriptors, preload with SRI, import, fallback, prefetch modes, $ui_* events, the consent banner, previews).

import {
  bindHtml,
  htmlUi,
  KitInput,
  kit,
  lookCss,
  mountUi,
  test as when,
} from "@ket/ui-kit/runtime";
import { describe, expect, test, vi } from "vitest";
import type { KetEvent, UiDescriptor, UiModule } from "../src/index.ts";
import { uiLook } from "../src/ui.ts";
import { mk, mockEdge, type Req, settle } from "./helpers.ts";

const json = (r: Req) => JSON.parse(r.body as string);

describe("kit runtime", () => {
  test("the binder: text and attribute bindings, each, if, actions, inputs; updates in place", () => {
    const root = document.createElement("div");
    const answer = vi.fn();
    const grant = vi.fn();
    const sent = vi.fn();
    const html = `
      <h2>{{ strings.title }}</h2>
      <a href="{{ links.bad }}">x</a><a id="ok" href="{{ links.policy }}">p</a>
      <ul><template data-ket-each="survey.questions" data-ket-as="q"><li>{{ index }}:{{ q.text }}</li></template></ul>
      <p data-ket-if="step == 1 && !done">first</p>
      <button data-ket-action="grantAll" data-ket-arg="all">ok</button>
      <form data-ket-action="save"><input name="analytics" value="on"><button>save</button></form>
      <input id="t" data-ket-input="why">
      <i id="code" onclick="{{ strings.title }}" style="{{ strings.title }}" srcdoc="{{ x }}"></i>
      <object id="obj" data="{{ links.bad }}"></object>`;
    const props = {
      strings: { title: "<b>Hi</b>" },
      links: { bad: "javascript:alert(1)", policy: "https://x.test/p" },
      survey: { questions: [{ text: "A" }, { text: "B" }] },
      step: 1,
      done: false,
      answers: { why: "because" },
      actions: { grantAll: grant, save: sent, answer },
    };
    const update = bindHtml(root, html, props);
    expect(root.querySelector("h2")?.textContent).toBe("<b>Hi</b>");
    expect(root.querySelector("h2 b")).toBeNull();
    expect(root.querySelector("a")?.hasAttribute("href")).toBe(false);
    expect(root.querySelector("#ok")?.getAttribute("href")).toBe("https://x.test/p");
    // props never become code: event handlers, srcdoc and style bindings are dropped; data is a URL
    expect(root.querySelector("#code")?.attributes.length).toBe(1);
    expect(root.querySelector("#obj")?.hasAttribute("data")).toBe(false);
    expect([...root.querySelectorAll("li")].map((l) => l.textContent)).toEqual(["0:A", "1:B"]);
    expect(root.querySelector("p")?.textContent).toBe("first");
    expect((root.querySelector("#t") as HTMLInputElement).value).toBe("because");

    (root.querySelector("button") as HTMLButtonElement).click();
    expect(grant).toHaveBeenCalledWith("all");
    (root.querySelector("form") as HTMLFormElement).dispatchEvent(
      new Event("submit", { cancelable: true }),
    );
    expect(sent).toHaveBeenCalledWith({ analytics: "on" });
    const t = root.querySelector("#t") as HTMLInputElement;
    t.value = "new";
    t.dispatchEvent(new Event("input"));
    expect(answer).toHaveBeenCalledWith("why", "new");

    update({
      ...props,
      step: 2,
      strings: { title: "Bye" },
      survey: { questions: [{ text: "C" }] },
    });
    expect(root.querySelector("h2")?.textContent).toBe("Bye");
    expect(root.querySelector("p")).toBeNull();
    expect([...root.querySelectorAll("li")].map((l) => l.textContent)).toEqual(["0:C"]);
    update({ ...props, step: 1 });
    expect(root.querySelector("p")?.textContent).toBe("first");
  });

  test("the expression grammar has no eval", () => {
    const s = { a: { b: 2 }, s: "x", n: null };
    expect(when("a.b == 2", s)).toBe(true);
    expect(when("a.b > 2 || s == 'x'", s)).toBe(true);
    expect(when("!n && a.b <= 1", s)).toBe(false);
    expect(when("constructor.constructor", s)).toBe(false);
    expect(when("alert(1)", s)).toBe(false);
  });

  test("look tokens become --ket-* properties for both schemes; CSS-breaking values are dropped", () => {
    const look = uiLook({ accent: "#047857", scheme: "auto", font: "Inter;}body{x:y" });
    const css = lookCss(look, ":host");
    expect(css).toContain(`--ket-accent:${look.light.accent}`);
    expect(css).toContain("@media (prefers-color-scheme:dark){:host{");
    expect(css).toContain(`--ket-surface:${look.dark.surface}`);
    expect(css).not.toContain("}body{");
  });

  test("mountUi: a component in a shadow root with props, strings and env; update, focus trap, unmount", async () => {
    const dismiss = vi.fn();
    const C = (p: Record<string, unknown>) => {
      const b = document.createElement("button");
      b.textContent = `${(p.strings as Record<string, string>).ok} ${p.n} ${(p.look as { scheme: string }).scheme}`;
      return b;
    };
    const m = mountUi(C, {
      id: "uik_1",
      look: uiLook({ scheme: "dark" }),
      strings: { ok: "OK" },
      env: { dir: "rtl", locale: "ar" },
      props: { n: 1 },
      actions: { dismiss },
      modal: true,
    });
    const host = document.querySelector("ket-ui[data-ket-ui=uik_1]") as HTMLElement;
    const box = host.shadowRoot?.querySelector("[data-ket-root]") as HTMLElement;
    expect(box.getAttribute("dir")).toBe("rtl");
    expect(box.textContent).toBe("OK 1 dark");
    m.update({ n: 2 });
    expect(box.textContent).toBe("OK 2 dark");
    box.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
    expect(dismiss).toHaveBeenCalled();
    await m.unmount();
    expect(document.querySelector("ket-ui")).toBeNull();
  });

  test("mountUi: an HTML snippet with a behaviour module", async () => {
    const seen = vi.fn();
    const ui = htmlUi('<p class="x">{{ strings.t }}</p>', [
      { default: (p: { root: HTMLElement }) => seen(p.root.querySelector("p")?.textContent) },
    ]);
    const m = mountUi(ui, { strings: { t: "Hello" }, props: {} });
    expect(seen).toHaveBeenCalledWith("Hello");
    await m.unmount();
  });
});

// --- the loader --------------------------------------------------------------------------------------------------

const D = (o: Partial<UiDescriptor> = {}): UiDescriptor => ({
  id: "uik_1",
  kind: "survey",
  v: "uiv_1",
  rt: "preact@11.2.0",
  js: "e.js",
  css: "c.css",
  sri: { js: "sha384-e", css: "sha384-c" },
  pre: [
    ["rt.js", "sha384-r"],
    ["e.js", "sha384-e"],
  ],
  sandbox: "shadow",
  prefetch: "show",
  props: "static",
  locale: "en",
  dir: "ltr",
  ...o,
});

function setup(
  ui: Record<string, UiDescriptor>,
  o: { importer?: (u: string) => Promise<UiModule> } = {},
) {
  const edge = mockEdge((r) => {
    if (r.path === "/f/v1/evaluate" && json(r).include?.includes("ui"))
      return { body: { version: 1, flags: {}, ui, ui_look: { accent: "#047857" } } };
    if (r.path.startsWith("/u/v1/")) return new Response(".x{}");
    return undefined;
  });
  const preload = vi.fn(async (_u: string, _s: string | undefined) => {});
  const mounted: Record<string, unknown>[] = [];
  const unmount = vi.fn(async () => {});
  const mod: UiModule = {
    default: "C",
    __ket_mount: (_ui, opts) => {
      mounted.push(opts);
      return { update: vi.fn(), unmount };
    },
  };
  const importer = vi.fn(o.importer ?? (async (_u: string) => mod));
  const events: KetEvent[] = [];
  const ket = mk({
    consent: "granted",
    ui: { preload, importer, timeoutMs: 200 },
    beforeSend: (e) => {
      events.push(e);
      return e;
    },
  });
  const ev = (name: string) => events.filter((e) => e.event === name);
  return { edge, preload, importer, mounted, unmount, ket, ev };
}

describe("ket.ui (the loader)", () => {
  test("fetches the descriptors once; show preloads the graph with SRI, imports the entry, mounts it", async () => {
    const s = setup({ survey: D() });
    await s.ket.ui.ready();
    const req = s.edge.reqs.find((r) => r.path === "/f/v1/evaluate") as Req;
    expect(json(req)).toMatchObject({ keys: [], exposures: "none", include: ["ui"] });
    expect(s.ket.ui.descriptor("survey:srv_9")?.id).toBe("uik_1");
    expect(s.preload).not.toHaveBeenCalled();

    const answer = vi.fn();
    const h = await s.ket.ui.show("survey:srv_9", { props: { step: 0 }, actions: { answer } });
    expect(h.custom).toBe(true);
    const base = `https://ket.test/u/v1/${(req.headers.authorization as string).slice("Bearer ".length)}/`;
    expect(s.preload.mock.calls).toEqual([
      [`${base}rt.js`, "sha384-r"],
      [`${base}e.js`, "sha384-e"],
    ]);
    expect(s.importer).toHaveBeenCalledWith(`${base}e.js`);
    const [m] = s.mounted;
    expect(m).toMatchObject({ css: ".x{}", props: { step: 0 }, modal: undefined, id: "uik_1" });
    expect((m.look as { light: { accent: string } }).light.accent).toMatch(/^#/);
    await settle();
    expect(s.ev("$ui_shown")[0].properties).toMatchObject({
      $ui_id: "uik_1",
      $ui_version: "uiv_1",
      $ui_variant: "",
      $ui_slot: "survey:srv_9",
    });

    // actions are tracked; dismiss closes the UI
    await (m.actions as Record<string, (...a: unknown[]) => Promise<unknown>>).answer("q", 1);
    expect(answer).toHaveBeenCalledWith("q", 1);
    await (m.actions as Record<string, () => Promise<unknown>>).dismiss?.();
    await s.ket.ui.show("survey", { actions: { dismiss: () => {} } });
    const second = s.mounted[1].actions as Record<string, () => Promise<unknown>>;
    await second.dismiss();
    expect(s.unmount).toHaveBeenCalledTimes(1);
    await settle();
    expect(s.ev("$ui_action")[0].properties).toMatchObject({ $ui_action: "answer" });
    expect(s.ev("$ui_dismissed")).toHaveLength(1);

    // files are immutable: the second show downloaded nothing again
    expect(s.preload).toHaveBeenCalledTimes(2);
    expect(s.edge.reqs.filter((r) => r.path.endsWith("/c.css"))).toHaveLength(1);
    expect(s.edge.reqs.find((r) => r.path.endsWith("/c.css"))?.path).toContain("/u/v1/ket_pk_");
  });

  test("a failing import, a deadline or no descriptor shows the built-in UI", async () => {
    const s = setup(
      { survey: D(), in_app: D({ id: "uik_2", js: "slow.js", pre: [] }) },
      {
        importer: async (u) => {
          if (u.endsWith("slow.js")) return new Promise(() => {});
          throw new Error("sri");
        },
      },
    );
    const fallback = vi.fn();
    expect((await s.ket.ui.show("survey", { fallback })).custom).toBe(false);
    expect(fallback).toHaveBeenCalledTimes(1);
    expect((await s.ket.ui.show("in_app", { fallback })).custom).toBe(false);
    expect((await s.ket.ui.show("crash_dialog", { fallback })).custom).toBe(false);
    expect(fallback).toHaveBeenCalledTimes(3);
    await settle();
    expect(s.ev("$ui_failed").map((e) => e.properties?.$ui_reason)).toEqual(["sri", "timeout"]);
  });

  test("an iframe item mounts in Ket's frame page: its modules never load in the host page", async () => {
    const s = setup({ in_app: D({ sandbox: "iframe" }) });
    const fallback = vi.fn();
    const shown = s.ket.ui.show("in_app", { fallback });
    await vi.waitFor(() => expect(document.querySelector("iframe")).not.toBeNull());
    const el = document.querySelector("iframe") as HTMLIFrameElement;
    expect(el.getAttribute("src")).toMatch(/\/u\/v1\/ket_pk_[^/]+\/frame\.html$/);
    expect(el.getAttribute("sandbox")).toBe("allow-scripts allow-forms");
    // a non-modal item takes the pointer only over the box its frame reports
    expect(el.style.clipPath).toBe("inset(100%)");
    dispatchEvent(
      new MessageEvent("message", {
        data: { t: "ket-ui:box", x: 10, y: 20, w: 100, h: 50 },
        source: el.contentWindow,
      }),
    );
    expect(el.style.clipPath).toBe("inset(20px 0px 0px 10px)");
    // the frame never answers here: the deadline shows the built-in UI
    expect((await shown).custom).toBe(false);
    expect(fallback).toHaveBeenCalledTimes(1);
    expect(document.querySelector("iframe")).toBeNull();
    expect(s.importer).not.toHaveBeenCalled();
    expect(s.preload).not.toHaveBeenCalled();
  });

  test("prefetch modes: intent on hover only, idle once eligible, eager at start", async () => {
    const s = setup({
      feedback_widget: D({
        id: "w",
        prefetch: "intent",
        pre: [["w.js", "sha384-w"]],
        css: undefined,
      }),
      in_app: D({ id: "i", prefetch: "idle", pre: [["i.js", "sha384-i"]], css: undefined }),
      crash_dialog: D({ id: "c", prefetch: "eager", pre: [["c.js", "sha384-c"]], css: undefined }),
    });
    await s.ket.ui.ready();
    await settle();
    const got = () => s.preload.mock.calls.map((c) => c[0].split("/").pop());
    expect(got()).toEqual(["c.js"]);
    const btn = document.createElement("button");
    document.body.append(btn);
    s.ket.ui.intent(btn, "feedback_widget");
    await settle();
    expect(got()).toEqual(["c.js"]);
    btn.dispatchEvent(new Event("pointerenter"));
    btn.dispatchEvent(new Event("pointerenter"));
    await settle();
    expect(got()).toEqual(["c.js", "w.js"]);
    s.ket.ui.eligible("in_app");
    await vi.waitFor(() => expect(got()).toEqual(["c.js", "w.js", "i.js"]));
    expect(s.importer).not.toHaveBeenCalled();
    btn.remove();
  });

  test("a bound consent banner shows by itself while a decision is needed", async () => {
    const s = setup({ consent_banner: D({ kind: "consent_banner", prefetch: "eager" }) });
    s.ket.consent.denyAll();
    await s.ket.ui.ready();
    await settle();
    // decided: nothing shows
    expect(s.importer).not.toHaveBeenCalled();

    const t = setup({ consent_banner: D({ kind: "consent_banner", prefetch: "eager" }) });
    // a pending decision (opt_in region)
    const ket = mk({ consent: "pending", ui: { preload: t.preload, importer: t.importer } });
    await ket.ui.ready();
    await vi.waitFor(() => expect(t.importer).toHaveBeenCalled());
    const m = t.mounted.at(-1) as Record<string, unknown>;
    expect(Object.keys(m.actions as object).sort()).toEqual([
      "denyAll",
      "dismiss",
      "grantAll",
      "openPreferences",
      "save",
    ]);
    await (m.actions as Record<string, () => Promise<unknown>>).denyAll();
    expect(ket.consent.get().analytics).toBe("denied");
    expect(t.unmount).toHaveBeenCalled();
  });

  test("a preview link: sent with the descriptors request, shown without events", async () => {
    history.replaceState(null, "", "/?ket_ui_preview=uip_abc");
    const s = setup({ survey: D({ preview: true }) });
    await s.ket.ui.ready();
    const req = s.edge.reqs.find((r) => r.path === "/f/v1/evaluate") as Req;
    expect(json(req).ui_preview).toBe("uip_abc");
    const pill = [...document.querySelectorAll("div")].find((d) =>
      d.shadowRoot?.textContent?.includes("Preview"),
    );
    expect(pill).toBeTruthy();
    pill?.remove();
    await s.ket.ui.show("survey");
    await settle();
    expect(s.ev("$ui_shown")).toHaveLength(0);
    history.replaceState(null, "", "/");
  });

  test("without options.ui the built-in UI shows and nothing is fetched", async () => {
    const edge = mockEdge();
    const ket = mk({ consent: "granted" });
    const fallback = vi.fn();
    expect((await ket.ui.show("survey", { fallback })).custom).toBe(false);
    expect(fallback).toHaveBeenCalled();
    expect(ket.ui.descriptor("survey")).toBeNull();
    expect(edge.reqs.some((r) => r.path === "/f/v1/evaluate")).toBe(false);
  });
});

describe("kit inputs (19 §9.1)", () => {
  test("data-ket-kit renders the step's question through the kit, falling back to the built-in kit", async () => {
    const { builtinKit } = await import("@ket/ui/survey");
    const answer = vi.fn();
    const survey = { id: "s", questions: [{ id: "nps", type: "nps", prompt: "?" }] };
    const k = { ...kit({}, {}), fallback: builtinKit() };
    const m = mountUi(htmlUi('<div id="slot" data-ket-kit="current"></div>'), {
      props: { survey, step: 0, answers: {}, kit: k },
      actions: { answer },
    });
    const host = document.querySelector("ket-ui") as HTMLElement;
    const slot = host.shadowRoot?.querySelector("#slot") as HTMLElement;
    const nine = slot.shadowRoot?.querySelector<HTMLInputElement>('input[value="9"]');
    expect(nine).toBeTruthy();
    (nine as HTMLInputElement).checked = true;
    nine?.dispatchEvent(new Event("change"));
    expect(answer).toHaveBeenCalledWith("nps", 9);
    await m.unmount();
  });

  test("KitInput in a component template mounts the kit's input with the survey's answers", async () => {
    const seen: Record<string, unknown>[] = [];
    const k = kit(
      { nps: async () => ({ default: "Nps" }) },
      {},
      (_c: unknown, el: Element, p: Record<string, unknown>) => {
        seen.push(p);
        el.textContent = "own";
        return { update() {}, unmount() {} };
      },
    );
    const T = (p: Record<string, unknown>) =>
      KitInput({ question: (p.survey as { questions: unknown[] }).questions[0] });
    const m = mountUi(T, {
      props: {
        survey: { id: "s", questions: [{ id: "nps", type: "nps", prompt: "?" }] },
        step: 0,
        answers: { nps: 4 },
        kit: k,
      },
      actions: { answer: () => {} },
    });
    await vi.waitFor(() => expect(seen.length).toBe(1));
    expect(seen[0]).toMatchObject({ value: 4, question: { id: "nps" } });
    await m.unmount();
  });
});
