import { readFileSync } from "node:fs";
import type { BannerConfig, ConsentState } from "@ket/js";
import { init } from "@ket/js";
import { afterEach, describe, expect, test, vi } from "vitest";
import "../src/consent-banner/index.ts";
// @ts-expect-error: a plain .mjs build script
import { item } from "../scripts/registry.mjs";
import type { ConsentLike, KetConsentBanner } from "../src/consent-banner/index.ts";

const pending: ConsentState = {
  analytics: "pending",
  marketing: "pending",
  personalization: "pending",
  replay: "pending",
  ai_logging: "pending",
};

const fake = (
  o: { needsPrompt?: boolean; banner?: Partial<BannerConfig>; state?: ConsentState } = {},
) => {
  const set = vi.fn();
  const ket: ConsentLike = {
    consent: {
      get: () => o.state ?? pending,
      set,
      ready: Promise.resolve(),
      needsPrompt: o.needsPrompt ?? true,
      banner: (o.banner ?? null) as BannerConfig | null,
    },
  };
  return { ket, set };
};

const mount = async (ket: ConsentLike | null, attrs: Record<string, string> = {}) => {
  const el = document.createElement("ket-consent-banner") as KetConsentBanner;
  for (const [k, v] of Object.entries(attrs)) el.setAttribute(k, v);
  el.ket = ket;
  document.body.append(el);
  await el.refresh();
  return el;
};
const $ = (el: Element, sel: string) => el.shadowRoot?.querySelector(sel) as HTMLElement | null;
const $$ = (el: Element, sel: string) =>
  [...(el.shadowRoot?.querySelectorAll(sel) ?? [])] as HTMLElement[];
const click = (el: Element, a: string) => $(el, `button[data-a="${a}"]`)?.click();
const visible = (el: Element) => !$(el, ".w")?.hasAttribute("hidden");

afterEach(() => {
  document.body.innerHTML = "";
  vi.unstubAllGlobals();
  localStorage.clear();
});

describe("<ket-consent-banner>", () => {
  test("the env's look styles it under the code's config.look", async () => {
    const { ket } = fake({
      banner: { look: { scheme: "dark", accent: "#047857", radius: 4, font: "Georgia;}<x>" } },
    });
    const el = await mount(ket);
    const css = $(el, "style")?.textContent ?? "";
    expect(css).toMatch(/:host\{--ket-banner-bg:#[0-9a-f]{6}/);
    expect(css).toContain("--ket-banner-radius:4px");
    // values cannot close the rule
    expect(css).toContain("--ket-banner-font:Georgiax");
    expect(css).not.toContain("prefers-color-scheme:dark){:host{--ket-banner-bg");
    el.config = { look: { radius: 20 } };
    expect($(el, "style")?.textContent).toContain("--ket-banner-radius:20px");
  });

  test("the first layer: a labelled dialog, Reject all with the same weight as Accept all", async () => {
    const { ket } = fake();
    const el = await mount(ket);
    expect(visible(el)).toBe(true);
    const dialog = $(el, "[role=dialog]") as HTMLElement;
    expect(dialog.getAttribute("aria-labelledby")).toBe("t");
    expect(dialog.getAttribute("aria-modal")).toBe("false");
    expect($(el, "#t")?.textContent).toBe("Privacy choices");
    const reject = $(el, 'button[data-a="reject"]') as HTMLElement;
    const accept = $(el, 'button[data-a="accept"]') as HTMLElement;
    expect(reject.className).toBe(accept.className);
    // focus moved into the dialog
    expect(el.shadowRoot?.activeElement?.id).toBe("t");
  });

  test("Reject all and Accept all record every shown purpose with the banner version", async () => {
    const { ket, set } = fake({ banner: { version: "v9", purposes: ["analytics", "marketing"] } });
    const el = await mount(ket);
    click(el, "reject");
    expect(set).toHaveBeenLastCalledWith(
      { analytics: false, marketing: false },
      { source: "banner", bannerVersion: "v9" },
    );
    expect(visible(el)).toBe(false);
    el.open();
    click(el, "accept");
    expect(set).toHaveBeenLastCalledWith(
      { analytics: true, marketing: true },
      { source: "banner", bannerVersion: "v9" },
    );
  });

  test("the settings layer: nothing pre-ticked, granular save, Escape goes back", async () => {
    const { ket, set } = fake();
    const el = await mount(ket);
    click(el, "customize");
    const inputs = $$(el, "input[role=switch]") as HTMLInputElement[];
    expect(inputs.map((i) => [i.name, i.checked])).toEqual([
      ["analytics", false],
      ["marketing", false],
      ["personalization", false],
    ]);
    expect(inputs[0].getAttribute("aria-describedby")).toBe("d-analytics");
    inputs[0].checked = true;
    el.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
    expect($(el, "fieldset")).toBeNull();
    click(el, "customize");
    ($$(el, "input")[2] as HTMLInputElement).checked = true;
    click(el, "save");
    expect(set).toHaveBeenLastCalledWith(
      { analytics: false, marketing: false, personalization: true },
      { source: "banner" },
    );
  });

  test("hidden when no prompt is needed or the region does not ask; a persistent settings button", async () => {
    const granted = { ...pending, analytics: "granted" as const };
    const { ket } = fake({ needsPrompt: false, state: granted });
    const el = await mount(ket);
    expect(visible(el)).toBe(false);
    click(el, "settings");
    expect(visible(el)).toBe(true);
    expect(($(el, 'input[name="analytics"]') as HTMLInputElement).checked).toBe(true);

    const quiet = await mount(fake({ banner: { show: false } }).ket);
    expect(visible(quiet)).toBe(false);
    const off = await mount(fake({ needsPrompt: false }).ket, { "settings-link": "off" });
    expect($(off, 'button[data-a="settings"]')).toBeNull();
  });

  test("ket.consent.showSettings() opens the settings layer", async () => {
    const { ket } = fake({ needsPrompt: false });
    const el = await mount(ket);
    window.dispatchEvent(new CustomEvent("ket:consent-settings"));
    expect($(el, "fieldset")).not.toBeNull();
  });

  test("texts per locale, links and the modal layout's focus trap", async () => {
    const { ket } = fake({
      banner: {
        layout: "modal",
        default_locale: "en",
        texts: { de: { title: "Datenschutz", accept_all: "Alle akzeptieren" } },
        links: { privacy_policy: "https://a.io/privacy", imprint: "javascript:alert(1)" },
      },
    });
    const el = await mount(ket, { locale: "de-AT" });
    expect($(el, "#t")?.textContent).toBe("Datenschutz");
    expect($(el, 'button[data-a="accept"]')?.textContent).toBe("Alle akzeptieren");
    expect($(el, 'button[data-a="reject"]')?.textContent).toBe("Reject all");
    expect($$(el, "a").map((a) => a.getAttribute("href"))).toEqual(["https://a.io/privacy"]);
    expect($(el, "[role=dialog]")?.getAttribute("aria-modal")).toBe("true");
    const last = $$(el, ".p button").at(-1) as HTMLElement;
    last.focus();
    el.dispatchEvent(new KeyboardEvent("keydown", { key: "Tab", bubbles: true }));
    expect(el.shadowRoot?.activeElement).toBe($$(el, ".p a, .p button")[0]);
  });

  test("text is escaped", async () => {
    const { ket } = fake({ banner: { texts: { en: { title: "<img src=x onerror=1>" } } } });
    const el = await mount(ket, { locale: "en" });
    expect($(el, "img")).toBeNull();
    expect($(el, "#t")?.textContent).toBe("<img src=x onerror=1>");
  });

  test("without a client the choice is dispatched as ket:consent", async () => {
    const seen = vi.fn();
    window.addEventListener("ket:consent", seen);
    const el = await mount(null);
    click(el, "accept");
    window.removeEventListener("ket:consent", seen);
    expect((seen.mock.calls[0][0] as CustomEvent).detail).toEqual({
      analytics: "granted",
      marketing: "granted",
      personalization: "granted",
    });
  });

  test("with @ket/js in an opt_in region: Reject all sends only the proof record", async () => {
    const reqs: { path: string; body: unknown }[] = [];
    vi.stubGlobal(
      "fetch",
      vi.fn(async (url: string, o?: RequestInit) => {
        const path = new URL(url).pathname;
        reqs.push({ path, body: o?.body });
        const body =
          path === "/f/v1/bootstrap"
            ? {
                consent_region: "DE",
                consent_mode: "opt_in",
                banner: { show: true, version: "b7", layout: "bar", purposes: ["analytics"] },
              }
            : { accepted: 1 };
        return new Response(JSON.stringify(body), {
          headers: { "content-type": "application/json" },
        });
      }),
    );
    const ket = init("ket_pk_banner", {
      host: "https://ket.test",
      autocapture: false,
      crashes: false,
    });
    ket.track("held");
    const el = await mount(ket);
    expect(visible(el)).toBe(true);
    click(el, "reject");
    await ket.flush();
    const proof = reqs.find((r) => r.path === "/i/v1/e");
    expect(JSON.parse(proof?.body as string)).toMatchObject({
      event: "$consent",
      consent: 0x4000,
      properties: { source: "banner", banner_version: "b7" },
    });
    expect(reqs.some((r) => r.path === "/i/v1/batch")).toBe(false);
    expect(ket.consent.needsPrompt).toBe(false);
    await ket.shutdown();
  });
});

describe("shadcn registry item", () => {
  test("both committed copies are current (pnpm --filter @ket/ui registry)", () => {
    const want = item();
    for (const f of [
      "../registry/consent-banner.json",
      "../../../server/priv/static/r/consent-banner.json",
    ])
      expect(readFileSync(new URL(f, import.meta.url), "utf8")).toBe(want);
    expect(JSON.parse(want).files[0].content).toContain("export function ConsentBanner");
  });
});
