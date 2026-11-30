import { FeedbackError } from "@ket/ui/feedback";
import { describe, expect, test, vi } from "vitest";
import { mk, mockEdge, type Req, settle } from "./helpers.ts";

const ENV = "/i/v1/envelope";

/** The envelope's lines: header, then item header + payload pairs (06 §2.2.1). */
const parse = async (r: Req) => {
  const text = await (r.body as unknown as Blob).text();
  const lines = text.split("\n");
  const items: { head: Record<string, unknown>; body: string }[] = [];
  for (let i = 1; i + 1 < lines.length; i += 2)
    items.push({ head: JSON.parse(lines[i]), body: lines[i + 1] });
  return { header: JSON.parse(lines[0]), items, text };
};
const envelopes = (edge: ReturnType<typeof mockEdge>) => edge.reqs.filter((r) => r.path === ENV);
const accepted = () => ({
  body: { id: null, accepted: 0, feedback: [{ id: "fbk_1", duplicate: false }] },
});

describe("ket.feedback.send", () => {
  test("one ket.feedback item with links, source and identity under consent", async () => {
    const edge = mockEdge((r) => (r.path === ENV ? accepted() : undefined));
    const ket = mk({ consent: "granted", client: "web", release: "web@1.4.2" });
    ket.identify("u_1", undefined, undefined, { userToken: "aaa.bbb.ccc" });
    const r = await ket.feedback.send({
      message: "Coupon field does nothing",
      kind: "bug",
      sentiment: "negative",
      email: "x@y.z",
      links: { crashId: "crs_1", conversationId: "cnv_1" },
      metadata: { plan: "free" },
      source: "widget",
    });
    expect(r).toEqual({ id: "fbk_1", duplicate: false });
    const [req] = envelopes(edge);
    expect(req.headers.authorization).toMatch(/^Bearer ket_pk_/);
    expect(req.headers["content-type"]).toBe("application/x-ket-envelope");
    const { header, items } = await parse(req);
    expect(header.sdk.name).toBe("ket.js");
    expect(header.user_token).toBe("aaa.bbb.ccc");
    expect(typeof header.consent).toBe("number");
    expect(items).toHaveLength(1);
    const [{ head, body }] = items;
    expect(head).toMatchObject({ type: "ket.feedback", content_type: "application/json" });
    expect(head.length).toBe(new TextEncoder().encode(body).length);
    const f = JSON.parse(body);
    expect(f).toMatchObject({
      kind: "bug",
      sentiment: "negative",
      message: "Coupon field does nothing",
      email: "x@y.z",
      source: "widget",
      client: "web",
      release: "web@1.4.2",
      metadata: { plan: "free" },
      links: { crash_id: "crs_1", ai: { conversation_id: "cnv_1" } },
      user: { app_user_id: "u_1", anonymous_id: ket.anonymousId },
    });
    expect(f.feedback_id).toMatch(/^[0-9a-f-]{36}$/);
    expect(f.session_id).toBeTruthy();
    expect(f.url).toBe(location.href);
  });

  test("without consent the item is anonymous and carries no token", async () => {
    const edge = mockEdge((r) => (r.path === ENV ? accepted() : undefined));
    const ket = mk({ consent: "pending" });
    await ket.feedback.send({ message: "hi" });
    const { header, items } = await parse(envelopes(edge)[0]);
    const f = JSON.parse(items[0].body);
    expect(header.user_token).toBeUndefined();
    expect(f.user).toBeUndefined();
    expect(f.session_id).toBeUndefined();
  });

  test("a screenshot is an attachment item the feedback item names", async () => {
    const edge = mockEdge((r) => (r.path === ENV ? accepted() : undefined));
    const ket = mk();
    const png = new Blob([new Uint8Array([0x89, 0x50, 0x4e, 0x47, 1, 2, 3])], {
      type: "image/webp",
    });
    await ket.feedback.send({ message: "look", screenshot: png });
    const { items } = await parse(envelopes(edge)[0]);
    expect(items).toHaveLength(2);
    expect(JSON.parse(items[0].body).screenshot_attachment).toBe("screenshot.webp");
    expect(items[1].head).toEqual({
      type: "attachment",
      length: 7,
      filename: "screenshot.webp",
      content_type: "image/webp",
    });
  });

  test("a refusal is a FeedbackError with the status, code and Retry-After", async () => {
    mockEdge((r) =>
      r.path === ENV
        ? {
            status: 429,
            body: { title: "feedback rate limit exceeded", code: "rate_limited" },
            headers: { "retry-after": "30" },
          }
        : undefined,
    );
    const ket = mk();
    const e = await ket.feedback.send({ message: "x" }).catch((x) => x);
    expect(e).toBeInstanceOf(FeedbackError);
    expect(e).toMatchObject({ status: 429, code: "rate_limited", retryAfter: 30 });
    await expect(ket.feedback.send({ message: "  " })).rejects.toMatchObject({ status: 400 });
  });

  test("a network failure is status 0", async () => {
    mockEdge((r) => (r.path === ENV ? "network" : undefined));
    await expect(mk().feedback.send({ message: "x" })).rejects.toMatchObject({ status: 0 });
  });
});

describe("ket.feedback.config", () => {
  test("the widget config in JS casing, with the built-in lists for missing ones", async () => {
    const options = [
      { value: "bad", label: "Bad", score: 0 },
      { value: "good", label: "Good", icon: "🎉", score: 1 },
    ];
    const edge = mockEdge((r) =>
      r.path === "/i/v1/feedback/config"
        ? {
            body: {
              version: "abc",
              kinds: [],
              sentiment_options: options,
              email_field: false,
              screenshots: true,
              consent_text: "I agree",
              look: { accent: "#047857", trigger: { position: "bottom-left" } },
            },
          }
        : undefined,
    );
    const cfg = await mk().feedback.config();
    expect(cfg).toEqual({
      version: "abc",
      kinds: ["bug", "idea", "praise", "question", "other"],
      sentimentOptions: options,
      emailField: false,
      screenshots: true,
      consentText: "I agree",
      look: { accent: "#047857", trigger: { position: "bottom-left" } },
    });
    expect(
      edge.reqs.find((r) => r.path === "/i/v1/feedback/config")?.headers.authorization,
    ).toMatch(/^Bearer /);
  });

  test("a failed read throws (the widget falls back)", async () => {
    mockEdge((r) => (r.path === "/i/v1/feedback/config" ? { status: 503 } : undefined));
    await expect(mk().feedback.config()).rejects.toMatchObject({ status: 503 });
  });
});

const host = () => document.querySelector("[data-ket-feedback]") as HTMLElement;
const shadow = () => host().shadowRoot as ShadowRoot;

describe("widget and crash report dialog", () => {
  test("ket.feedback.open shows the configured widget and sends through the envelope", async () => {
    const edge = mockEdge((r) => {
      if (r.path === "/i/v1/feedback/config")
        return {
          body: {
            version: "v",
            kinds: ["bug", "idea"],
            sentiment_options: [
              { value: "meh", label: "Meh", score: 0.2 },
              { value: "yay", label: "Yay", score: 0.9 },
            ],
            email_field: true,
            screenshots: false,
            consent_text: null,
          },
        };
      return r.path === ENV ? accepted() : undefined;
    });
    const ket = mk();
    await ket.feedback.open({ metadata: { page: "cart" } });
    const root = shadow();
    expect(root.querySelector("[role=dialog]")?.getAttribute("aria-modal")).toBe("true");
    const labels = [...root.querySelectorAll(".opts label")].map((l) => l.textContent);
    expect(labels).toEqual(["Meh", "Yay"]);
    (root.querySelector("textarea") as HTMLTextAreaElement).value = "broken";
    (root.querySelector("input[value=yay]") as HTMLInputElement).checked = true;
    (root.querySelector("form") as HTMLFormElement).requestSubmit();
    await vi.waitFor(() => expect(envelopes(edge)).toHaveLength(1));
    const f = JSON.parse((await parse(envelopes(edge)[0])).items[0].body);
    expect(f).toMatchObject({ message: "broken", sentiment: "yay", kind: "bug", source: "widget" });
    expect(f.metadata).toEqual({ page: "cart" });
    ket.feedback.close();
    await vi.waitFor(() => expect(root.querySelector("[role=dialog]")).toBeNull());
  });

  test("showReportDialog links the last crash; crashDialog opens it after an unhandled crash", async () => {
    const edge = mockEdge((r) => {
      if (r.path === "/i/v1/feedback/config") return { status: 500 };
      return r.path === ENV && typeof r.body !== "string" ? accepted() : undefined;
    });
    const ket = mk({ crashes: { globalHandlers: false }, feedback: { crashDialog: true } });
    ket.captureException(new Error("boom"), { handled: false });
    await vi.waitFor(() => expect(shadow()?.querySelector("form")).toBeTruthy());
    const crash = edge.reqs.find((r) => r.path === ENV && typeof r.body === "string") as Req;
    const crashId = JSON.parse((crash.body as string).split("\n")[2]).event_id;
    const root = shadow();
    expect(root.querySelector("h2")?.textContent).toBe("It looks like something went wrong");
    expect((root.querySelector("select") as HTMLSelectElement).value).toBe("bug");
    (root.querySelector("textarea") as HTMLTextAreaElement).value = "I clicked save";
    (root.querySelector("form") as HTMLFormElement).requestSubmit();
    await vi.waitFor(() =>
      expect(edge.reqs.filter((r) => r.path === ENV && typeof r.body !== "string")).toHaveLength(1),
    );
    const fb = edge.reqs.find((r) => r.path === ENV && typeof r.body !== "string") as Req;
    const f = JSON.parse((await parse(fb)).items[0].body);
    expect(f).toMatchObject({ source: "crash_dialog", kind: "bug", links: { crash_id: crashId } });
    // at most once per page load: a crash loop does not reopen it
    ket.feedback.close();
    await vi.waitFor(() => expect(shadow()?.querySelector("[role=dialog]")).toBeNull());
    ket.captureException(new Error("again"), { handled: false });
    await vi.waitFor(() =>
      expect(edge.reqs.filter((r) => r.path === ENV && typeof r.body === "string")).toHaveLength(2),
    );
    await settle();
    expect(shadow()?.querySelector("[role=dialog]")).toBeNull();
  });
});
