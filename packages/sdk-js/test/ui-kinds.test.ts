// The UI Kit kinds wired to the SDK paths (roadmap #377, 19 §3, §8): fixture custom UIs for the consent banner,
// the feedback widget (with a screenshot), the crash dialog and an in-app message act through the same endpoints as
// the built-in UIs; script props from POST /f/v1/ui/props (fail-open); the built-in UI is each kind's fallback.

import { describe, expect, test, vi } from "vitest";
import type { InAppMessage, KetEvent, UiDescriptor, UiModule } from "../src/index.ts";
import { type Handler, mk, mockEdge, type Req, settle } from "./helpers.ts";

const json = (r: Req) => JSON.parse(r.body as string);
const ENV = "/i/v1/envelope";

const D = (kind: string, o: Partial<UiDescriptor> = {}): UiDescriptor => ({
  id: `uik_${kind}`,
  kind,
  v: "uiv_1",
  rt: "preact@11.2.0",
  js: "e.js",
  sri: { js: "sha384-e" },
  pre: [["e.js", "sha384-e"]],
  sandbox: "shadow",
  prefetch: "show",
  props: "static",
  ...o,
});

/** The envelope's feedback item and the names of its other items. */
const feedbackOf = async (r: Req) => {
  const lines = (await (r.body as unknown as Blob).text()).split("\n");
  const items: { head: Record<string, unknown>; body: string }[] = [];
  for (let i = 1; i + 1 < lines.length; i += 2)
    items.push({ head: JSON.parse(lines[i]), body: lines[i + 1] });
  const fb = items.find((i) => i.head.type === "ket.feedback");
  return { item: JSON.parse(fb?.body ?? "{}"), types: items.map((i) => i.head.type) };
};

type Actions = Record<string, (...a: unknown[]) => Promise<unknown>>;

function setup(ui: Record<string, UiDescriptor>, extra: Handler = () => undefined, o = {}) {
  const edge = mockEdge((r, n) => {
    const out = extra(r, n);
    if (out) return out;
    if (r.path === "/f/v1/evaluate" && json(r).include?.includes("ui"))
      return { body: { version: 1, flags: {}, ui, ui_look: null } };
    if (r.path === "/i/v1/feedback/config")
      return { body: { version: "v", kinds: ["bug", "idea"], screenshots: true } };
    if (r.path === ENV)
      return { body: { id: null, accepted: 0, feedback: [{ id: "fbk_1", duplicate: false }] } };
    return undefined;
  });
  const mounted: Record<string, unknown>[] = [];
  const unmount = vi.fn(async () => {});
  const mod: UiModule = {
    default: "C",
    __ket_mount: (_ui, opts) => {
      mounted.push(opts);
      return { update: vi.fn(), unmount };
    },
  };
  const events: KetEvent[] = [];
  const ket = mk({
    consent: "granted",
    ui: { preload: async () => {}, importer: async () => mod, timeoutMs: 500 },
    beforeSend: (e) => {
      events.push(e);
      return e;
    },
    ...o,
  });
  const ev = (name: string) => events.filter((e) => e.event === name);
  const last = () => mounted.at(-1) as { props: Record<string, unknown>; actions: Actions };
  return { edge, ket, mounted, unmount, ev, last };
}

describe("custom UIs of each kind act through the built-in paths", () => {
  test("consent banner: grantAll grants every purpose and closes", async () => {
    const s = setup(
      { consent_banner: D("consent_banner", { prefetch: "eager" }) },
      () => undefined,
      {
        consent: "pending",
      },
    );
    await s.ket.ui.ready();
    await vi.waitFor(() => expect(s.mounted).toHaveLength(1));
    await s.last().actions.grantAll();
    expect(s.ket.consent.get().analytics).toBe("granted");
    expect(s.unmount).toHaveBeenCalled();
  });

  test("feedback widget: config in, submit with a screenshot through the envelope, then closed", async () => {
    const s = setup({ feedback_widget: D("feedback_widget", { modal: true }) });
    await s.ket.feedback.open({ links: { eventId: "evt_1" }, metadata: { plan: "pro" } });
    const m = s.last();
    expect(m.props.config).toMatchObject({ version: "v", kinds: ["bug", "idea"] });
    expect(Object.keys(m.actions).sort()).toEqual([
      "captureScreenshot",
      "close",
      "dismiss",
      "submit",
    ]);
    // the built-in widget is not shown
    expect(document.querySelector("[data-ket-feedback]")).toBeNull();

    const shot = new Blob([new Uint8Array([137, 80, 78, 71])], { type: "image/png" });
    await m.actions.submit({ kind: "bug", text: "Coupon does nothing", screenshot: shot });
    const req = s.edge.reqs.find((r) => r.path === ENV) as Req;
    const { item, types } = await feedbackOf(req);
    expect(item).toMatchObject({
      kind: "bug",
      message: "Coupon does nothing",
      source: "widget",
      screenshot_attachment: "screenshot.png",
      links: { event_id: "evt_1" },
      metadata: { plan: "pro" },
    });
    expect(types).toContain("attachment");
    expect(s.unmount).toHaveBeenCalledTimes(1);
    await settle();
    expect(s.ev("$ui_action")[0].properties).toMatchObject({ $ui_action: "submit" });
  });

  test("feedback widget: a failed submit keeps it open", async () => {
    const s = setup({ feedback_widget: D("feedback_widget") }, (r) =>
      r.path === ENV ? { status: 429, body: { code: "rate_limited" } } : undefined,
    );
    await s.ket.feedback.open();
    await expect(s.last().actions.submit({ text: "x" })).rejects.toThrow();
    expect(s.unmount).not.toHaveBeenCalled();
  });

  test("feedback widget: ket.feedback.close() closes the custom widget", async () => {
    const s = setup({ feedback_widget: D("feedback_widget") });
    await s.ket.feedback.open();
    s.ket.feedback.close();
    await vi.waitFor(() => expect(s.unmount).toHaveBeenCalledTimes(1));
  });

  test("crash dialog: showReportDialog with the crash id; submit sends a bug report linked to it", async () => {
    const s = setup({ crash_dialog: D("crash_dialog", { modal: true }) });
    await s.ket.showReportDialog({ crashId: "crs_9" });
    const m = s.last();
    expect(m.props).toMatchObject({ crashId: "crs_9", summary: "" });
    expect(m.actions.captureScreenshot).toBeUndefined();
    await m.actions.submit({ text: "It crashed on save", email: "a@b.c" });
    const { item } = await feedbackOf(s.edge.reqs.find((r) => r.path === ENV) as Req);
    expect(item).toMatchObject({
      kind: "bug",
      source: "crash_dialog",
      message: "It crashed on save",
      email: "a@b.c",
      links: { crash_id: "crs_9" },
    });
    expect(s.unmount).toHaveBeenCalledTimes(1);
  });

  test("in-app message: the bound UI gets the message; dismiss records $message_dismissed", async () => {
    const msg: InAppMessage = {
      id: "iam_1",
      key: "spring",
      version: 1,
      kind: "modal",
      priority: 50,
      delayMs: 0,
      trigger: { manual: true },
      content: {
        title: "Spring sale",
        buttons: [{ label: "Go", action: { type: "event", event: "sale_opened" } }],
      },
    } as InAppMessage;
    const s = setup({ "in_app:spring": D("in_app", { prefetch: "idle" }) }, (r) =>
      r.path === "/f/v1/evaluate" && json(r).include?.includes("messages")
        ? { body: { version: 1, flags: {}, messages: [msg] } }
        : undefined,
    );
    await s.ket.messages.show("spring");
    await vi.waitFor(() => expect(s.mounted).toHaveLength(1));
    const m = s.last();
    expect(m.props.message).toMatchObject({ id: "iam_1", key: "spring", kind: "modal" });
    expect(document.querySelector("[data-ket-in-app]")).toBeNull();
    await vi.waitFor(() => expect(s.ev("$message_shown")).toHaveLength(1));

    await m.actions.click(0);
    await settle();
    expect(s.ev("$message_clicked")[0].properties).toMatchObject({
      $message_key: "spring",
      $button: 0,
    });
    expect(s.ev("sale_opened")).toHaveLength(1);
    expect(s.unmount).toHaveBeenCalledTimes(1);

    // shown again by key, then dismissed
    await s.ket.messages.open(msg);
    await vi.waitFor(() => expect(s.mounted).toHaveLength(2));
    await s.last().actions.dismiss();
    await settle();
    expect(s.ev("$message_dismissed")[0].properties).toMatchObject({ $message_id: "iam_1" });
  });

  test("without a bound UI each kind shows its built-in one", async () => {
    const s = setup({});
    await s.ket.feedback.open();
    expect(document.querySelector("[data-ket-feedback]")).not.toBeNull();
    expect(s.mounted).toHaveLength(0);
  });
});

describe("script props (19 §8)", () => {
  test("a props: script UI asks /f/v1/ui/props with its slot and merges the answer under the caller's", async () => {
    const s = setup(
      { in_app: D("in_app", { props: "script", data: { tone: "calm", seats: 0 } }) },
      (r) =>
        r.path === "/f/v1/ui/props"
          ? { body: { props: { seats: 3, tone: "calm" }, source: "script" } }
          : undefined,
    );
    await s.ket.ui.show("in_app:spring", { props: { message: { key: "spring" } } });
    const req = s.edge.reqs.find((r) => r.path === "/f/v1/ui/props") as Req;
    expect(json(req)).toMatchObject({ slot: "in_app:spring", context: { user: {} } });
    expect(s.last().props).toEqual({ tone: "calm", seats: 3, message: { key: "spring" } });
  });

  test("a failing props call keeps the static props; a static UI never asks", async () => {
    const s = setup(
      {
        in_app: D("in_app", { props: "script", data: { seats: 0 } }),
        crash_dialog: D("crash_dialog"),
      },
      (r) => (r.path === "/f/v1/ui/props" ? { status: 500 } : undefined),
    );
    const h = await s.ket.ui.show("in_app");
    expect(h.custom).toBe(true);
    expect(s.last().props).toEqual({ seats: 0 });
    await s.ket.ui.show("crash_dialog");
    expect(s.edge.reqs.filter((r) => r.path === "/f/v1/ui/props")).toHaveLength(1);
  });
});
