// In-app messages (05 §11.6, #214): the trigger micro-evaluator, the Shadow DOM renderer (kinds, ARIA, focus trap,
// Esc, text only), and the `ket.messages` manager over a mock edge: eligibility from /f/v1/evaluate, event and
// manual triggers, custom kinds handed to onMessage, the inbox and stream `message` events.
import { describe, expect, test, vi } from "vitest";
import { glob, render, safeUrl } from "../src/in-app.ts";
import { matchWhere } from "../src/kir-lite.ts";
import type { InAppMessage } from "../src/types.ts";
import { mk, mockEdge, type Req, sse } from "./helpers.ts";

const json = (r: Req) => JSON.parse(r.body as string);
const msgReqs = (reqs: Req[], what = "messages") =>
  reqs.filter((r) => r.path === "/f/v1/evaluate" && json(r).include?.includes(what));

const MODAL: InAppMessage = {
  id: "iam_1",
  key: "upgrade",
  version: 2,
  kind: "modal",
  priority: 50,
  delayMs: 0,
  trigger: { event: "checkout", where: ["==", ["v", "ctx.plan"], "free"], regex: {} },
  content: {
    title: "<b>Upgrade</b>",
    body: "Unlimited projects.",
    buttons: [
      { label: "Track", action: { type: "event", event: "upgrade_clicked" } },
      { label: "Later", style: "secondary", action: { type: "dismiss" } },
    ],
  },
};

const noop = { click: () => {}, dismiss: () => {}, closed: () => {} };
const rootOf = (key: string) =>
  (document.querySelector(`[data-ket-in-app="${key}"]`) as HTMLElement | null)?.shadowRoot ?? null;
const key = (el: Element, k: string, shift = false) =>
  el.dispatchEvent(
    new KeyboardEvent("keydown", { key: k, shiftKey: shift, bubbles: true, composed: true }),
  );

describe("kir-lite", () => {
  const ctx = { ctx: { path: "/billing/plans", tags: ["a", "b"], n: 3 }, app: { version: "2.0" } };
  test("the opcodes the server allows", () => {
    expect(matchWhere(undefined, undefined, ctx)).toBe(true);
    expect(matchWhere(["fn", "startsWith", ["v", "ctx.path"], "/billing"], {}, ctx)).toBe(true);
    expect(matchWhere(["fn", "startsWith", ["v", ["ctx", "path"]], "/x"], {}, ctx)).toBe(false);
    expect(matchWhere(["re", ["v", "ctx.path"], "r0"], { r0: "^/billing/\\w+$" }, ctx)).toBe(true);
    expect(matchWhere(["in", "b", ["v", "ctx.tags"]], {}, ctx)).toBe(true);
    expect(
      matchWhere(["and", [">", ["v", "ctx.n"], 2], ["not", ["has", "ctx.missing"]]], {}, ctx),
    ).toBe(true);
    expect(matchWhere(["exists", ["v", "ctx.tags"], "t", ["==", ["v", "t"], "b"]], {}, ctx)).toBe(
      true,
    );
    expect(matchWhere(["all", ["v", "ctx.tags"], "t", ["==", ["v", "t"], "b"]], {}, ctx)).toBe(
      false,
    );
    expect(matchWhere(["==", ["+", ["v", "ctx.n"], 1], 4], {}, ctx)).toBe(true);
  });

  test("a type error or an unknown opcode is no match", () => {
    expect(matchWhere([">", ["v", "ctx.path"], 1], {}, ctx)).toBe(false);
    expect(matchWhere(["semver", "1.0.0"], {}, ctx)).toBe(false);
    expect(matchWhere(["/", 1, 0], {}, ctx)).toBe(false);
    expect(matchWhere(["v", "ctx.path"], {}, ctx)).toBe(false); // not a boolean
  });
});

describe("helpers", () => {
  test("glob and safeUrl", () => {
    expect(glob("/billing/*", "/billing/plans")).toBe(true);
    expect(glob("/billing/*", "/settings")).toBe(false);
    expect(glob("/a.b", "/axb")).toBe(false);
    for (const u of ["https://x.test/a", "/upgrade"]) expect(safeUrl(u)).toBe(true);
    for (const u of ["javascript:alert(1)", "//evil.test", "/\\evil.test", "data:x", 1])
      expect(safeUrl(u)).toBe(false);
  });
});

describe("renderer", () => {
  test("a modal: dialog ARIA, text only, focus trapped, Esc dismisses and restores focus", () => {
    const before = document.createElement("button");
    document.body.append(before);
    before.focus();
    const ev = { click: vi.fn(), dismiss: vi.fn(), closed: vi.fn() };
    const h = render(
      { ...MODAL, content: { ...MODAL.content, image: "javascript:alert(1)" } },
      {},
      ev,
    );
    expect(h).not.toBeNull();
    const root = rootOf("upgrade") as ShadowRoot;
    const card = root.querySelector(".card") as HTMLElement;
    expect(card.getAttribute("role")).toBe("dialog");
    expect(card.getAttribute("aria-modal")).toBe("true");
    expect(root.querySelector(`#${card.getAttribute("aria-labelledby")}`)?.textContent).toBe(
      "<b>Upgrade</b>",
    );
    expect(root.querySelector("b")).toBeNull();
    expect(root.querySelector("img")).toBeNull();
    expect(root.querySelector(".scrim")).not.toBeNull();
    expect(root.querySelector("style")?.textContent).toContain("prefers-reduced-motion");

    const buttons = [...root.querySelectorAll("button")];
    expect(root.activeElement).toBe(buttons[0]); // the close button
    buttons[buttons.length - 1].focus();
    key(buttons[buttons.length - 1], "Tab");
    expect(root.activeElement).toBe(buttons[0]);
    key(buttons[0], "Tab", true);
    expect(root.activeElement).toBe(buttons[buttons.length - 1]);

    key(card, "Escape");
    expect(ev.dismiss).toHaveBeenCalledOnce();
    expect(ev.closed).toHaveBeenCalledOnce();
    expect(rootOf("upgrade")).toBeNull();
    expect(document.activeElement).toBe(before);
    before.remove();
  });

  test("every kind renders; a banner is a region; a tooltip needs its anchor; custom is the app's", () => {
    const m = (kind: string, content: Record<string, unknown> = { title: "Hi" }) =>
      ({ ...MODAL, key: kind, kind, content }) as InAppMessage;
    for (const kind of ["banner", "slide_in", "fullscreen"]) {
      const h = render(
        m(kind),
        { colorScheme: "dark", theme: { "--ket-iam-accent": "red" } },
        noop,
      );
      const host = document.querySelector(`[data-ket-in-app="${kind}"]`) as HTMLElement;
      expect(host.dataset.scheme).toBe("dark");
      expect(host.style.getPropertyValue("--ket-iam-accent")).toBe("red");
      expect(host.shadowRoot?.querySelector(".card")?.classList.contains(kind)).toBe(true);
      h?.close();
    }
    const b = render(m("banner"), {}, noop);
    expect(rootOf("banner")?.querySelector(".card")?.getAttribute("role")).toBe("region");
    b?.close();
    expect(render(m("tooltip", { title: "Hi", anchor: "#nope" }), {}, noop)).toBeNull();
    const a = document.createElement("div");
    a.id = "anchor";
    document.body.append(a);
    const t = render(m("tooltip", { title: "Hi", anchor: "#anchor" }), {}, noop);
    expect(rootOf("tooltip")?.querySelector(".tooltip")).not.toBeNull();
    t?.close();
    a.remove();
    expect(render(m("custom"), {}, noop)).toBeNull();
    expect(document.querySelectorAll("[data-ket-in-app]")).toHaveLength(0);
  });
});

describe("ket.messages", () => {
  const served = (messages: InAppMessage[], inbox: InAppMessage[] = []) =>
    mockEdge((r) => {
      if (r.path !== "/f/v1/evaluate") return undefined;
      const inc = json(r).include ?? [];
      if (inc.includes("messages")) return { body: { version: 1, flags: {}, messages } };
      if (inc.includes("inbox")) return { body: { version: 1, flags: {}, inbox } };
      return undefined;
    });

  test("an event trigger with its where shows the modal and records $message_* events", async () => {
    const edge = served([MODAL]);
    const ket = mk({ consent: "granted" });
    expect((await ket.messages.eligible()).map((m) => m.key)).toEqual(["upgrade"]);
    const [r] = msgReqs(edge.reqs);
    expect(json(r)).toMatchObject({ include: ["messages"], keys: [] });

    ket.track("checkout", { plan: "pro" });
    await new Promise((r) => setTimeout(r, 5));
    expect(rootOf("upgrade")).toBeNull();

    ket.track("checkout", { plan: "free" });
    await vi.waitFor(() => expect(rootOf("upgrade")).not.toBeNull());
    const first = rootOf("upgrade")?.querySelector(".row button") as HTMLButtonElement;
    first.click();
    expect(rootOf("upgrade")).toBeNull();
    // shown once per version on this page
    ket.track("checkout", { plan: "free" });
    await new Promise((r) => setTimeout(r, 5));
    expect(rootOf("upgrade")).toBeNull();

    await ket.flush();
    const events = edge.kpk().flatMap((d) => d.events);
    const shown = events.find((e) => e.event === "$message_shown");
    expect(shown?.properties).toMatchObject({
      $message_id: "iam_1",
      $message_key: "upgrade",
      $message_kind: "modal",
    });
    expect(events.find((e) => e.event === "$message_clicked")?.properties).toMatchObject({
      $message_key: "upgrade",
      $button: 0,
    });
    expect(events.find((e) => e.event === "upgrade_clicked")?.properties).toMatchObject({
      $message_key: "upgrade",
    });
  });

  test("custom kinds go to onMessage; show(key) for a manual trigger; the app reports", async () => {
    const custom = {
      ...MODAL,
      id: "iam_2",
      key: "promo",
      kind: "custom",
      trigger: { manual: true },
      content: { any: 1 },
    } as InAppMessage;
    const edge = served([custom]);
    const ket = mk({ consent: "granted" });
    const seen: InAppMessage[] = [];
    ket.messages.onMessage((m) => void seen.push(m));
    expect(await ket.messages.show("nope")).toBe(false);
    await ket.messages.show("promo");
    await vi.waitFor(() => expect(seen.map((m) => m.key)).toEqual(["promo"]));
    expect(document.querySelector("[data-ket-in-app]")).toBeNull();
    ket.messages.dismissed("iam_2");
    await vi.waitFor(async () => {
      await ket.flush();
      expect(
        edge
          .kpk()
          .flatMap((d) => d.events)
          .map((e) => e.event),
      ).toContain("$message_dismissed");
    });
  });

  test("the inbox asks for include inbox and marks its events", async () => {
    const entry = { ...MODAL, inbox: { at: 1, read: false } } as InAppMessage;
    const edge = served([], [entry]);
    const ket = mk({ consent: "granted" });
    const list = await ket.messages.inbox();
    expect(list.map((m) => m.key)).toEqual(["upgrade"]);
    expect(msgReqs(edge.reqs, "inbox")).toHaveLength(1);
    ket.messages.shown("iam_1");
    await vi.waitFor(async () => {
      await ket.flush();
      const e = edge
        .kpk()
        .flatMap((d) => d.events)
        .find((x) => x.event === "$message_shown");
      expect(e?.properties).toMatchObject({ $inbox: true, $message_key: "upgrade" });
    });
  });

  test("the flag stream asks for messages and its message events change eligibility", async () => {
    const streams: ReturnType<typeof sse>[] = [];
    const edge = mockEdge((r) => {
      if (r.path === "/f/v1/stream") {
        streams.push(sse());
        return streams[streams.length - 1].res;
      }
      if (r.path === "/f/v1/evaluate" && json(r).include)
        return { body: { version: 1, flags: {}, messages: [] } };
      return undefined;
    });
    const ket = mk({ consent: "granted", messages: { auto: true } });
    expect(await ket.messages.eligible()).toEqual([]);
    await vi.waitFor(() =>
      expect(edge.streamReqs().some((r) => json(r).include?.includes("messages"))).toBe(true),
    );
    const s = streams[streams.length - 1];
    s.send("values", { version: 1, flags: {} });
    s.send("message", { ...MODAL, eligible: true });
    await vi.waitFor(async () =>
      expect((await ket.messages.eligible()).map((m) => m.id)).toEqual(["iam_1"]),
    );
    s.send("message", { id: "iam_1", eligible: false });
    await vi.waitFor(async () => expect(await ket.messages.eligible()).toEqual([]));
  });

  test("a dismissForever dismissal is remembered on the device (Ket may not get the event)", async () => {
    const m = { ...MODAL, dismissForever: true } as InAppMessage;
    served([m]);
    const opts = { consent: "granted", bootstrap: { anonymousId: "dev-1" } } as const;
    const a = mk(opts);
    await a.messages.eligible();
    a.track("checkout", { plan: "free" });
    await vi.waitFor(() => expect(rootOf("upgrade")).not.toBeNull());
    (rootOf("upgrade")?.querySelectorAll(".row button")[1] as HTMLButtonElement).click();
    expect(rootOf("upgrade")).toBeNull();
    await a.shutdown();

    // the next page load: Ket still serves it, the SDK does not show it again
    const b = mk(opts);
    await b.messages.eligible();
    b.track("checkout", { plan: "free" });
    await new Promise((r) => setTimeout(r, 5));
    expect(rootOf("upgrade")).toBeNull();
    // another user on the device still sees it
    const c = mk({ ...opts, bootstrap: { anonymousId: "dev-2" } });
    await c.messages.eligible();
    c.track("checkout", { plan: "free" });
    await vi.waitFor(() => expect(rootOf("upgrade")).not.toBeNull());
  });
});
