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
