import { describe, expect, test, vi } from "vitest";
import { mk, mockEdge, type Req } from "./helpers.ts";

const SURVEY = {
  id: "srv_1",
  key: "nps",
  name: "NPS",
  description: null,
  questions: [
    { id: "nps", type: "nps", prompt: "Recommend us?", required: true },
    { id: "why", type: "open_text", prompt: "Why?" },
  ],
  feedback_config: { version: "v1", look: { accent: "#047857" } },
};

const json = (r: Req) => JSON.parse(r.body as string);
const surveyReqs = (reqs: Req[]) =>
  reqs.filter((r) => r.path === "/f/v1/evaluate" && json(r).include?.includes("surveys"));

describe("ket.surveys", () => {
  test("check asks /f/v1/evaluate for surveys only, with the user and token", async () => {
    const edge = mockEdge((r) =>
      r.path === "/f/v1/evaluate" && json(r).include
        ? { body: { version: 1, flags: {}, surveys: [SURVEY] } }
        : undefined,
    );
    const ket = mk({ appVersion: "2.1.0" });
    ket.identify("u_1", undefined, undefined, { userToken: "aaa.bbb.ccc" });
    const s = await ket.surveys.check();
    expect(s?.id).toBe("srv_1");
    const [req] = surveyReqs(edge.reqs);
    expect(req.headers.authorization).toMatch(/^Bearer ket_pk_/);
    expect(req.headers["ket-user-token"]).toBe("aaa.bbb.ccc");
    expect(json(req)).toEqual({
      context: { user: { anonymousId: ket.anonymousId, appId: "u_1" }, app: { version: "2.1.0" } },
      keys: [],
      exposures: "none",
      include: ["surveys"],
    });
  });

  test("show renders the served survey and sends the answers as a survey feedback item", async () => {
    const edge = mockEdge((r) => {
      if (r.path === "/f/v1/evaluate" && json(r).include)
        return { body: { version: 1, flags: {}, surveys: [SURVEY] } };
      if (r.path === "/i/v1/envelope")
        return { body: { feedback: [{ id: "fbk_1", duplicate: false }] } };
      return undefined;
    });
    const ket = mk({ consent: "granted" });
    expect(await ket.surveys.show()).toBe(true);
    const root = (document.querySelector("[data-ket-survey]") as HTMLElement)
      .shadowRoot as ShadowRoot;
    expect(root.querySelector("h2")?.textContent).toBe("Recommend us? *");
    // the env's look from the served config
    expect([...root.querySelectorAll("style")].map((s) => s.textContent).join("")).toContain(
      "--ket-fb-accent:",
    );
    const nine = root.querySelector<HTMLInputElement>('input[value="9"]') as HTMLInputElement;
    nine.checked = true;
    nine.dispatchEvent(new Event("change"));
    (root.querySelector("form") as HTMLFormElement).requestSubmit();
    await vi.waitFor(() => expect(root.querySelector("textarea")).toBeTruthy());
    const ta = root.querySelector("textarea") as HTMLTextAreaElement;
    ta.value = "Fast";
    ta.dispatchEvent(new Event("input"));
    (root.querySelector("form") as HTMLFormElement).requestSubmit();
    await vi.waitFor(() => expect(edge.reqs.some((r) => r.path === "/i/v1/envelope")).toBe(true));
    const env = edge.reqs.find((r) => r.path === "/i/v1/envelope") as Req;
    const text = await (env.body as unknown as Blob).text();
    const item = JSON.parse(text.split("\n")[2]);
    expect(item).toMatchObject({
      source: "survey",
      metadata: { survey_id: "srv_1", answers: { nps: 9, why: "Fast" } },
    });
    expect(item.message).toBeUndefined();
    await vi.waitFor(() =>
      expect(root.querySelector("h2")?.textContent).toBe("Thank you for your answers!"),
    );
    ket.surveys.close();
    expect(document.querySelector("[data-ket-survey]")).toBeNull();
  });

  test("nothing to show: no survey, and a plain feedback send still needs a message", async () => {
    mockEdge();
    const ket = mk();
    expect(await ket.surveys.show()).toBe(false);
    expect(document.querySelector("[data-ket-survey]")).toBeNull();
    await expect(ket.feedback.send({ message: " " })).rejects.toThrow("a message is required");
  });
});

describe("ket.surveys with a UI Kit template (19 §9)", () => {
  const D = (id: string, js: string) => ({
    id,
    kind: id === "uik_t" ? "survey" : "survey_kit",
    v: "uiv_1",
    js,
    sri: {},
    pre: [],
    sandbox: "shadow",
    prefetch: "show",
    props: "static",
  });

  test("the template gets the survey, step, answers and a kit with the built-in fallback; answers are sent", async () => {
    const served = {
      ...SURVEY,
      ui: { template: D("uik_t", "t.js"), kit: D("uik_k", "k.js") },
    };
    const edge = mockEdge((r) => {
      if (r.path === "/f/v1/evaluate" && json(r).include?.includes("surveys"))
        return { body: { version: 1, flags: {}, surveys: [served] } };
      if (r.path === "/f/v1/evaluate") return { body: { version: 1, flags: {}, ui: {} } };
      if (r.path === "/i/v1/envelope")
        return { body: { feedback: [{ id: "fbk_1", duplicate: false }] } };
      return undefined;
    });
    const seen: Record<string, unknown>[] = [];
    let actions: Record<string, (...a: unknown[]) => unknown> = {};
    const template = {
      default: "T",
      __ket_mount: (_ui: unknown, o: Record<string, unknown>) => {
        seen.push(o.props as Record<string, unknown>);
        actions = o.actions as typeof actions;
        return { update: (p: Record<string, unknown>) => seen.push(p), unmount: async () => {} };
      },
    };
    const kitMod = {
      default: { kind: "kit", inputs: { nps: () => Promise.resolve({}) }, custom: {} },
    };
    const ket = mk({
      consent: "granted",
      ui: {
        preload: async () => {},
        importer: async (u: string) => (u.endsWith("k.js") ? kitMod : template) as never,
      },
    });
    expect(await ket.surveys.show()).toBe(true);
    const first = seen[0] as { survey: { id: string }; step: number; kit: Record<string, unknown> };
    expect(first.survey.id).toBe("srv_1");
    expect(first.step).toBe(0);
    expect(Object.keys(first.kit.inputs as object)).toEqual(["nps"]);
    expect(typeof first.kit.fallback).toBe("function");

    // required: next stays until answered
    await actions.next();
    expect(seen.at(-1)).toMatchObject({ step: 0, error: "required" });
    actions.answer("nps", 3);
    await actions.next();
    expect(seen.at(-1)).toMatchObject({ step: 1, answers: { nps: 3 } });
    actions.answer("why", "Slow");
    // a double click (next on the last question plus the template's own submit) sends once
    await Promise.all([actions.next(), actions.submit()]);
    await actions.submit();
    await vi.waitFor(() => expect(edge.reqs.some((r) => r.path === "/i/v1/envelope")).toBe(true));
    expect(edge.reqs.filter((r) => r.path === "/i/v1/envelope")).toHaveLength(1);
    const env = edge.reqs.find((r) => r.path === "/i/v1/envelope") as Req;
    const item = JSON.parse((await (env.body as unknown as Blob).text()).split("\n")[2]);
    expect(item).toMatchObject({
      source: "survey",
      metadata: { survey_id: "srv_1", answers: { nps: 3, why: "Slow" } },
    });
  });

  test("a template that fails to load shows the built-in renderer", async () => {
    mockEdge((r) => {
      if (r.path === "/f/v1/evaluate" && json(r).include?.includes("surveys"))
        return {
          body: {
            version: 1,
            flags: {},
            surveys: [{ ...SURVEY, ui: { template: D("uik_t", "t.js") } }],
          },
        };
      if (r.path === "/f/v1/evaluate") return { body: { version: 1, flags: {}, ui: {} } };
      return undefined;
    });
    const ket = mk({
      consent: "granted",
      ui: {
        preload: async () => {},
        importer: async () => Promise.reject(new Error("404")),
        timeoutMs: 200,
      },
    });
    expect(await ket.surveys.show()).toBe(true);
    expect(document.querySelector("[data-ket-survey]")).toBeTruthy();
    ket.surveys.close();
  });
});
