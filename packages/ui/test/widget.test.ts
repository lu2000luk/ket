import { afterEach, describe, expect, test, vi } from "vitest";
import {
  createFeedbackWidget,
  DEFAULT_CONFIG,
  derive,
  type FeedbackClient,
  type FeedbackConfig,
  FeedbackError,
  type FeedbackInput,
  type FeedbackWidget,
  type WidgetOptions,
} from "../src/feedback/index.ts";
import { iconOf } from "../src/feedback/widget.ts";
import { fromHex, lookCss, ratio } from "../src/look.ts";

const CFG: FeedbackConfig = {
  version: "v1",
  kinds: ["bug", "idea", "billing_issue"],
  sentimentOptions: [
    { value: "sad", label: "Sad", icon: "frown", score: 0 },
    { value: "ok", label: "Okay", score: 0.5 },
    { value: "great", label: "Great", icon: "🎉", score: 1 },
  ],
  emailField: true,
  screenshots: true,
  consentText: "You may contact me about this",
};

let widgets: FeedbackWidget[] = [];
afterEach(() => {
  for (const w of widgets) w.destroy();
  widgets = [];
  document.body.replaceChildren();
});

function setup(cfg: FeedbackConfig | Error = CFG, o: WidgetOptions = {}) {
  const client = {
    config: vi.fn(() => (cfg instanceof Error ? Promise.reject(cfg) : Promise.resolve(cfg))),
    send: vi.fn(async (_i: FeedbackInput) => ({ id: "fbk_1", duplicate: false })),
  } satisfies FeedbackClient;
  const w = createFeedbackWidget(client, o);
  widgets.push(w);
  const root = (document.querySelector("[data-ket-feedback]") as HTMLElement)
    .shadowRoot as ShadowRoot;
  const $ = <T extends Element = HTMLElement>(sel: string) => root.querySelector(sel) as T | null;
  const $$ = (sel: string) => [...root.querySelectorAll(sel)];
  const type = (sel: string, v: string) => {
    ($(sel) as unknown as HTMLInputElement).value = v;
  };
  const submit = () => ($("form") as unknown as HTMLFormElement).requestSubmit();
  return { client, w, root, $, $$, type, submit };
}

describe("the widget", () => {
  test("renders the configured fields in a modal dialog in Shadow DOM", async () => {
    const t = setup();
    expect(t.w.isOpen).toBe(false);
    await t.w.open();
    expect(t.w.isOpen).toBe(true);
    const dialog = t.$("[role=dialog]") as HTMLElement;
    expect(dialog.getAttribute("aria-modal")).toBe("true");
    expect(dialog.getAttribute("aria-labelledby")).toBe("kfb-t");
    expect(t.$("#kfb-t")?.textContent).toBe("Send feedback");
    expect(t.$$("select option").map((o) => o.textContent)).toEqual([
      "Bug",
      "Idea",
      "Billing issue",
    ]);
    // the configured options, in their order, built-in icon names as emoji
    expect(t.$$(".opts label").map((l) => l.textContent)).toEqual(["🙁Sad", "Okay", "🎉Great"]);
    expect(t.$("input[type=email]")).toBeTruthy();
    expect(t.$("input[name=screenshot]")).toBeTruthy();
    expect(t.$("input[name=consent]")?.parentElement?.textContent).toBe(CFG.consentText);
    expect(t.root.activeElement).toBe(t.$("textarea"));
    // the host is never in screenshots nor autocapture
    expect(document.querySelector("[data-ket-feedback]")?.hasAttribute("data-ket-no-capture")).toBe(
      true,
    );
  });

  test("falls back to the built-in set when the config cannot be read", async () => {
    const t = setup(new Error("offline"));
    await t.w.open();
    expect(t.$$(".opts input").map((i) => (i as HTMLInputElement).value)).toEqual(
      DEFAULT_CONFIG.sentimentOptions.map((o) => o.value),
    );
    expect(t.$$("select option")).toHaveLength(5);
  });

  test("a failed config fetch reuses the last good config, so a required consent box stays", async () => {
    const t = setup();
    await t.w.open();
    t.w.close();
    t.client.config.mockImplementationOnce(() => Promise.reject(new FeedbackError("busy", 429)));
    await t.w.open();
    expect(t.$("input[name=consent]")).toBeTruthy();
  });

  test("closing during a capture does not show a late screenshot", async () => {
    let done: (b: Blob) => void = () => {};
    const capture = vi.fn(() => new Promise<Blob>((r) => (done = r)));
    const url = vi.spyOn(URL, "createObjectURL");
    const t = setup(CFG, { capture });
    await t.w.open();
    const box = t.$("input[name=screenshot]") as HTMLInputElement;
    box.checked = true;
    box.dispatchEvent(new Event("change"));
    t.w.close();
    done(new Blob(["img"]));
    await new Promise((r) => setTimeout(r, 0));
    expect(url).not.toHaveBeenCalled();
    url.mockRestore();
  });

  test("kinds and options subset and reorder the configured ones; unknown values are ignored", async () => {
    const t = setup(CFG, { kinds: ["idea", "nope"], options: ["great", "sad", "gone"] });
    await t.w.open();
    // one kind left: no select, that kind is sent
    expect(t.$("select")).toBeNull();
    expect(t.$$(".opts input").map((i) => (i as HTMLInputElement).value)).toEqual(["great", "sad"]);
    t.type("textarea", "x");
    (t.$("input[name=consent]") as HTMLInputElement).checked = true;
    t.submit();
    await vi.waitFor(() => expect(t.client.send).toHaveBeenCalled());
    expect(t.client.send.mock.calls[0][0]).toMatchObject({ kind: "idea" });
  });

  test("email field, screenshots and consent follow the config", async () => {
    const t = setup({ ...CFG, emailField: false, screenshots: false, consentText: null });
    await t.w.open();
    expect(t.$("input[type=email]")).toBeNull();
    expect(t.$("input[name=screenshot]")).toBeNull();
    expect(t.$("input[name=consent]")).toBeNull();
  });

  test("validates before sending: message, email, consent", async () => {
    const t = setup();
    await t.w.open();
    t.submit();
    expect(t.$("[role=alert]")?.textContent).toBe("Please write a message.");
    expect(t.$("textarea")?.getAttribute("aria-invalid")).toBe("true");
    t.type("textarea", "It broke");
    t.type("input[type=email]", "not-an-email");
    t.submit();
    expect(t.$("[role=alert]")?.textContent).toBe("Please enter a valid email address.");
    t.type("input[type=email]", "me@example.com");
    t.submit();
    expect(t.$("[role=alert]")?.textContent).toBe("Please accept to send.");
    expect(t.client.send).not.toHaveBeenCalled();
  });

  test("sends the input, then thanks the user and calls onSubmit", async () => {
    const onSubmit = vi.fn();
    const t = setup(CFG, { onSubmit });
    await t.w.open({ links: { eventId: "e1" }, metadata: { plan: "pro" } });
    (t.$("select") as HTMLSelectElement).value = "idea";
    (t.$("input[value=great]") as HTMLInputElement).checked = true;
    t.type("textarea", "  Love the new chart  ");
    t.type("input[type=email]", "me@example.com");
    (t.$("input[name=consent]") as HTMLInputElement).checked = true;
    t.submit();
    await vi.waitFor(() => expect(onSubmit).toHaveBeenCalled());
    expect(t.client.send).toHaveBeenCalledWith({
      message: "Love the new chart",
      kind: "idea",
      source: "widget",
      sentiment: "great",
      email: "me@example.com",
      links: { eventId: "e1" },
      metadata: { plan: "pro" },
    });
    expect(onSubmit.mock.calls[0][0]).toEqual({ id: "fbk_1", duplicate: false });
    expect(t.$("[role=status] h2")?.textContent).toBe("Thank you! Your feedback was sent.");
  });

  test("a rate-limited send says so and lets the user retry", async () => {
    const t = setup({ ...CFG, consentText: null });
    t.client.send.mockRejectedValueOnce(new FeedbackError("slow down", 429, "rate_limited"));
    await t.w.open();
    t.type("textarea", "x");
    t.submit();
    await vi.waitFor(() =>
      expect(t.$("[role=alert]")?.textContent).toBe("Too many messages. Please try again later."),
    );
    expect((t.$("button[type=submit]") as HTMLButtonElement).disabled).toBe(false);
    t.submit();
    await vi.waitFor(() => expect(t.client.send).toHaveBeenCalledTimes(2));
  });

  test("a screenshot is previewed, sent, and can be removed", async () => {
    const shot = new Blob(["img"], { type: "image/webp" });
    const capture = vi.fn(async () => shot);
    const t = setup({ ...CFG, consentText: null }, { capture, mask: ".secret" });
    await t.w.open();
    const box = t.$("input[name=screenshot]") as HTMLInputElement;
    box.checked = true;
    box.dispatchEvent(new Event("change"));
    await vi.waitFor(() => expect(t.$(".shot")?.hasAttribute("hidden")).toBe(false));
    expect(capture).toHaveBeenCalledWith(expect.objectContaining({ mask: ".secret" }));
    expect(t.$(".shot img")?.getAttribute("alt")).toBe("Screenshot preview");
    t.type("textarea", "see image");
    t.submit();
    await vi.waitFor(() => expect(t.client.send).toHaveBeenCalled());
    expect(t.client.send.mock.calls[0][0]).toMatchObject({ screenshot: shot });
  });

  test("a failed screenshot unticks the box and says so", async () => {
    const t = setup(CFG, { capture: () => Promise.reject(new Error("tainted")) });
    await t.w.open();
    const box = t.$("input[name=screenshot]") as HTMLInputElement;
    box.checked = true;
    box.dispatchEvent(new Event("change"));
    await vi.waitFor(() =>
      expect(t.$("[role=alert]")?.textContent).toBe("The screenshot could not be taken."),
    );
    expect(box.checked).toBe(false);
  });

  test("Esc closes and gives focus back; Tab stays inside the dialog", async () => {
    const before = document.createElement("button");
    document.body.append(before);
    before.focus();
    const onClose = vi.fn();
    const t = setup(CFG, { onClose });
    await t.w.open();
    const dialog = t.$("[role=dialog]") as HTMLElement;
    const buttons = t.$$("button") as HTMLElement[];
    const last = buttons[buttons.length - 1];
    last.focus();
    const tab = new KeyboardEvent("keydown", { key: "Tab", bubbles: true, cancelable: true });
    last.dispatchEvent(tab);
    expect(tab.defaultPrevented).toBe(true);
    expect(t.root.activeElement).toBe(t.$("select"));
    dialog.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
    expect(t.w.isOpen).toBe(false);
    expect(t.$("[role=dialog]")).toBeNull();
    expect(document.activeElement).toBe(before);
    expect(onClose).toHaveBeenCalledOnce();
  });

  test("crash mode: its copy, kind bug, source crash_dialog, linked to the crash", async () => {
    const t = setup({ ...CFG, consentText: null });
    await t.w.open({ mode: "crash", links: { crashId: "crs_9" } });
    expect(t.$("#kfb-t")?.textContent).toBe("It looks like something went wrong");
    expect((t.$("select") as HTMLSelectElement).value).toBe("bug");
    t.type("textarea", "it crashed when I saved");
    t.submit();
    await vi.waitFor(() => expect(t.client.send).toHaveBeenCalled());
    expect(t.client.send.mock.calls[0][0]).toMatchObject({
      kind: "bug",
      source: "crash_dialog",
      links: { crashId: "crs_9" },
    });
  });

  test("i18n bundles, string overrides, theme variables and the floating trigger", async () => {
    const t = setup(CFG, {
      locale: "de-AT",
      strings: { send: "Abschicken" },
      theme: { "--ket-fb-accent": "#047857" },
      colorScheme: "auto",
      trigger: { position: "bottom-left" },
    });
    const hostEl = document.querySelector("[data-ket-feedback]") as HTMLElement;
    expect(hostEl.style.getPropertyValue("--ket-fb-accent")).toBe("#047857");
    expect(hostEl.dataset.scheme).toBe("auto");
    const trigger = t.$("button.trigger") as HTMLButtonElement;
    expect(trigger.className).toContain("left");
    expect(trigger.textContent).toBe("Feedback");
    trigger.click();
    await vi.waitFor(() => expect(t.$("form")).toBeTruthy());
    expect(t.$("#kfb-t")?.textContent).toBe("Feedback senden");
    expect(t.$("button[type=submit]")?.textContent).toBe("Abschicken");
    expect(t.$$("select option").map((o) => o.textContent)).toEqual([
      "Fehler",
      "Idee",
      "Billing issue",
    ]);
  });

  test("close while the config loads leaves it closed; destroy removes the host", async () => {
    let release: (c: FeedbackConfig) => void = () => {};
    const client = {
      config: () =>
        new Promise<FeedbackConfig>((r) => {
          release = r;
        }),
      send: vi.fn(),
    };
    const w = createFeedbackWidget(client as unknown as FeedbackClient);
    const p = w.open();
    expect(w.isOpen).toBe(true);
    w.close();
    release(CFG);
    await p;
    expect(w.isOpen).toBe(false);
    w.destroy();
    expect(document.querySelector("[data-ket-feedback]")).toBeNull();
  });
});

describe("the look", () => {
  test("the env's look styles the trigger and texts; code wins field by field", async () => {
    const look = {
      accent: "#ff0000",
      radius: 2,
      z: 99,
      trigger: {
        position: "top-left" as const,
        x: 40,
        y: 8,
        label: "",
        icon: "star",
        size: "lg" as const,
      },
      strings: { de: { title: "Sag es uns" } },
    };
    const t = setup(
      { ...CFG, look },
      { locale: "de-DE", trigger: true, look: { radius: 12, trigger: { size: "sm" } } },
    );
    const trigger = t.$("button.trigger") as HTMLButtonElement;
    expect(trigger.hidden).toBe(true);
    await vi.waitFor(() => expect(trigger.hidden).toBe(false));
    // icon-only: the label is the accessible name
    expect(trigger.className).toBe("trigger sm left top");
    expect(trigger.textContent).toBe(iconOf("star"));
    expect(trigger.getAttribute("aria-label")).toBe("Feedback");
    const css = t.$$("style")[1].textContent ?? "";
    expect(css).toContain("--ket-fb-radius:12px");
    expect(css).toContain("--ket-fb-z:99");
    expect(css).toContain("--ket-fb-x:40px");
    expect(css).toMatch(/--ket-fb-accent:#[0-9a-f]{6}/);
    await t.w.open();
    expect(t.$("#kfb-t")?.textContent).toBe("Sag es uns");
    expect(t.$(".by")?.textContent).toBe("Bereitgestellt von Ket");
  });

  test("branding off and theme variables beat the look", async () => {
    const t = setup(
      { ...CFG, look: { branding: false, scheme: "dark" } },
      { theme: { "--ket-fb-accent": "#047857" } },
    );
    await t.w.open();
    expect(t.$(".by")).toBeNull();
    const hostEl = document.querySelector("[data-ket-feedback]") as HTMLElement;
    expect(hostEl.dataset.scheme).toBe("dark");
    expect(hostEl.style.getPropertyValue("--ket-fb-accent")).toBe("#047857");
  });

  test("undefined code options and empty texts keep the env's values", async () => {
    const t = setup(
      { ...CFG, look: { radius: 3, trigger: { size: "lg" }, strings: { en: { title: "" } } } },
      { locale: "en", trigger: { size: undefined }, look: { radius: undefined } },
    );
    const trigger = t.$("button.trigger") as HTMLButtonElement;
    await vi.waitFor(() => expect(trigger.hidden).toBe(false));
    expect(trigger.className).toContain("lg");
    expect(t.$$("style")[1].textContent).toContain("--ket-fb-radius:3px");
    await t.w.open();
    expect(t.$("#kfb-t")?.textContent).not.toBe("");
  });

  test("a slow config does not hide the trigger; the first dialog waits for the look", async () => {
    vi.useFakeTimers();
    try {
      let answer: (c: FeedbackConfig) => void = () => {};
      const client = {
        config: vi.fn(() => new Promise<FeedbackConfig>((r) => (answer = r))),
        send: vi.fn(async () => ({ id: "fbk_1", duplicate: false })),
      } satisfies FeedbackClient;
      const w = createFeedbackWidget(client, { trigger: true });
      widgets.push(w);
      const root = (document.querySelector("[data-ket-feedback]") as HTMLElement)
        .shadowRoot as ShadowRoot;
      const trigger = root.querySelector("button.trigger") as HTMLButtonElement;
      expect(trigger.hidden).toBe(true);
      void w.open();
      const bd = root.querySelector(".backdrop") as HTMLElement;
      expect(bd.style.visibility).toBe("hidden");
      vi.advanceTimersByTime(1500);
      expect(trigger.hidden).toBe(false);
      expect(bd.style.visibility).toBe("");
      answer(CFG);
    } finally {
      vi.useRealTimers();
    }
  });

  test("css values cannot open a comment or load a url", () => {
    const css = lookCss(
      { font: "Inter, /*", vars: { "--a": "url(https://x.test/a.png)", "--b": "x@import" } },
      { sel: ":host", p: "ket-fb", scheme: "light", colors: false },
    );
    expect(css).not.toMatch(/\/\*|url\(|@/i);
  });

  test("derived colors hold the contrast minimums in both schemes", () => {
    type L = [number, number, number];
    const c = (a: string, b: string) => ratio(fromHex(a) as L, fromHex(b) as L);
    for (const background of ["#ffffff", "#fdf6e3", "#0b1020", "#7a7a7a", "#ff00ff"])
      for (const accent of ["#1d4ed8", "#ffff00", "#000000", "#ffffff", "#22c55e"])
        for (const contrast of [0, 30, 100])
          for (const dark of [false, true]) {
            const k = derive({ background, accent, contrast }, dark);
            expect(c(k.fg, k.bg)).toBeGreaterThanOrEqual(4.5);
            expect(c(k.muted, k.bg)).toBeGreaterThanOrEqual(4.5);
            expect(c(k.border, k.bg)).toBeGreaterThanOrEqual(3);
            expect(c(k.error, k.bg)).toBeGreaterThanOrEqual(4.5);
            expect(c(k["accent-fg"], k.accent)).toBeGreaterThanOrEqual(4.5);
          }
  });
});
