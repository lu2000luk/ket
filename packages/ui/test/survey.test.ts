import { afterEach, describe, expect, test, vi } from "vitest";
import {
  type Answers,
  createSurvey,
  nextIndex,
  path,
  pathAnswers,
  type SurveyDef,
  type SurveyOptions,
} from "../src/survey/index.ts";

const SURVEY: SurveyDef = {
  id: "srv_1",
  key: "nps",
  name: "NPS",
  description: "Two quick questions.",
  questions: [
    {
      id: "nps",
      type: "nps",
      prompt: "Recommend us?",
      required: true,
      low_label: "Not likely",
      high_label: "Very likely",
      logic: [{ if: "gte", value: 9, goto: "end" }],
    },
    {
      id: "use",
      type: "multi_choice",
      prompt: "Where do you use it?",
      choices: [
        { value: "web", label: "Web" },
        { value: "ios", label: "iOS" },
      ],
      other: true,
      none: true,
      logic: [{ if: "is", value: "none", goto: "end" }],
    },
    { id: "why", type: "open_text", prompt: "What should we fix?", placeholder: "Be honest" },
  ],
};

afterEach(() => document.body.replaceChildren());

function setup(o: SurveyOptions = {}, survey = SURVEY) {
  const submit = vi.fn(async (_s: SurveyDef, _a: Answers) => ({ id: "fbk_1" }));
  const onClose = vi.fn();
  const h = createSurvey(survey, { submit }, { onClose, ...o });
  const root = (document.querySelector("[data-ket-survey]") as HTMLElement)
    .shadowRoot as ShadowRoot;
  const $ = <T extends Element = HTMLElement>(sel: string) => root.querySelector(sel) as T | null;
  const $$ = <T extends Element = HTMLInputElement>(sel: string) => [
    ...root.querySelectorAll<T>(sel),
  ];
  const title = () => $("h2")?.textContent;
  const next = () => ($("form") as HTMLFormElement).requestSubmit();
  const pick = (value: string) => {
    const i = $$(`input[value="${value}"]`)[0];
    i.checked = !i.checked || i.type === "radio";
    i.dispatchEvent(new Event("change"));
  };
  return { h, root, $, $$, title, next, pick, submit, onClose };
}

describe("logic", () => {
  test("path and nextIndex follow the first rule that holds, forward only", () => {
    const qs = SURVEY.questions;
    expect(path(qs, { nps: 10 })).toEqual(["nps"]);
    expect(path(qs, { nps: 3 })).toEqual(["nps", "use", "why"]);
    expect(path(qs, { nps: 3, use: ["none"] })).toEqual(["nps", "use"]);
    expect(nextIndex(qs, 0, {})).toBe(1);
    expect(nextIndex(qs, 2, {})).toBe(-1);
    // answers off the path and an Other text without Other picked are not sent
    expect(pathAnswers(qs, { nps: 10, why: "x" })).toEqual({ nps: 10 });
    expect(pathAnswers(qs, { nps: 3, use: ["web"], "use.other": "x" })).toEqual({
      nps: 3,
      use: ["web"],
    });
    expect(pathAnswers(qs, { nps: 3, use: ["other"], "use.other": "Linux" })).toEqual({
      nps: 3,
      use: ["other"],
      "use.other": "Linux",
    });
  });
});

describe("the renderer", () => {
  test("a floating, labelled, non-modal card in Shadow DOM", () => {
    const t = setup();
    const card = t.$("[role=dialog]") as HTMLElement;
    expect(card.getAttribute("aria-modal")).toBe("false");
    expect(card.classList.contains("float")).toBe(true);
    expect(t.title()).toBe("Recommend us? *");
    expect(t.$$("input[type=radio]").map((i) => i.value)).toEqual(
      Array.from({ length: 11 }, (_, i) => String(i)),
    );
    expect(t.$(".ends")?.textContent).toBe("Not likelyVery likely");
    expect(t.$("p")?.textContent).toBe("Two quick questions.");
    // a promoter ends here, so the button says Submit once 9+ is picked
    expect(t.$("button[type=submit]")?.textContent).toBe("Next");
    t.pick("9");
    expect(t.$("button[type=submit]")?.textContent).toBe("Submit");
  });

  test("required questions block, logic branches, Back keeps answers, Submit sends the path", async () => {
    const t = setup();
    t.next();
    await Promise.resolve();
    expect(t.$("[role=alert]")?.textContent).toBe("Please answer this question.");
    expect(t.submit).not.toHaveBeenCalled();
    t.pick("4");
    t.next();
    await Promise.resolve();
    expect(t.title()).toBe("Where do you use it?");
    expect(t.$$(".opt span").map((s) => s.textContent)).toEqual([
      "Web",
      "iOS",
      "Other",
      "None of these",
    ]);
    // Other reveals its text field; None clears the others and is exclusive
    const text = t.$("input[type=text]") as HTMLInputElement;
    expect(text.hidden).toBe(true);
    t.pick("web");
    t.pick("other");
    expect(text.hidden).toBe(false);
    text.value = "Linux";
    text.dispatchEvent(new Event("input"));
    t.pick("none");
    expect(
      t
        .$$("input[type=checkbox]")
        .filter((i) => i.checked)
        .map((i) => i.value),
    ).toEqual(["none"]);
    expect(t.$("button[type=submit]")?.textContent).toBe("Submit");
    t.pick("web");
    expect(
      t
        .$$("input[type=checkbox]")
        .filter((i) => i.checked)
        .map((i) => i.value),
    ).toEqual(["web"]);
    // Back and forward again keeps what was picked
    (
      t.$$<HTMLButtonElement>("button").find((b) => b.textContent === "Back") as HTMLElement
    ).click();
    expect(t.title()).toBe("Recommend us? *");
    expect(t.$$("input[type=radio]").find((i) => i.checked)?.value).toBe("4");
    t.next();
    await Promise.resolve();
    expect(t.$$("input[type=checkbox]").find((i) => i.checked)?.value).toBe("web");
    t.next();
    await Promise.resolve();
    expect(t.title()).toBe("What should we fix?");
    expect((t.$("textarea") as HTMLTextAreaElement).placeholder).toBe("Be honest");
    const ta = t.$("textarea") as HTMLTextAreaElement;
    ta.value = "  Speed  ";
    ta.dispatchEvent(new Event("input"));
    t.next();
    await vi.waitFor(() => expect(t.submit).toHaveBeenCalled());
    // the Other text is dropped: Other is no longer picked
    expect(t.submit.mock.calls[0][1]).toEqual({ nps: 4, use: ["web"], why: "Speed" });
    await vi.waitFor(() => expect(t.title()).toBe("Thank you for your answers!"));
    (
      t.$$<HTMLButtonElement>("button").find((b) => b.textContent === "Close") as HTMLElement
    ).click();
    expect(t.onClose).toHaveBeenCalledWith(true);
    expect(document.querySelector("[data-ket-survey]")).toBeNull();
  });

  test("a pointer click on a score moves on; the keyboard only selects", async () => {
    const t = setup();
    const four = t.$$("input[type=radio]")[4];
    four.checked = true;
    four.dispatchEvent(new MouseEvent("click", { detail: 0 }));
    four.dispatchEvent(new Event("change"));
    expect(t.title()).toBe("Recommend us? *");
    four.dispatchEvent(new MouseEvent("click", { detail: 1 }));
    await Promise.resolve();
    expect(t.title()).toBe("Where do you use it?");
  });

  test("stars, inline mode, a start question, Esc and a failed send", async () => {
    const survey: SurveyDef = {
      id: "srv_2",
      questions: [
        { id: "a", type: "open_text", prompt: "First" },
        {
          id: "stars",
          type: "rating",
          prompt: "Rate it",
          scale: 5,
          display: "stars",
          required: true,
        },
      ],
    };
    const t = setup({ inline: true, start: "stars", dismissible: false, locale: "de" }, survey);
    expect(t.$("[role=group]")?.classList.contains("inline")).toBe(true);
    expect(t.$(".x")).toBeNull();
    expect(t.title()).toBe("Rate it *");
    expect(t.$$("input")[2].getAttribute("aria-label")).toBe("3 Sterne");
    t.pick("3");
    expect(t.$$(".stars span").map((s) => s.classList.contains("on"))).toEqual([
      true,
      true,
      true,
      false,
      false,
    ]);
    t.submit.mockRejectedValueOnce(Object.assign(new Error("x"), { status: 429 }));
    t.next();
    await vi.waitFor(() =>
      expect(t.$("[role=alert]")?.textContent).toBe(
        "Zu viele Antworten. Bitte in einer Minute erneut versuchen.",
      ),
    );
    expect((t.$("button[type=submit]") as HTMLButtonElement).disabled).toBe(false);

    // a floating survey closes on Esc, unanswered
    document.body.replaceChildren();
    const f = setup();
    (f.$("[role=dialog]") as HTMLElement).dispatchEvent(
      new KeyboardEvent("keydown", { key: "Escape", bubbles: true }),
    );
    expect(f.onClose).toHaveBeenCalledWith(false);
  });

  test("goTo follows an editor; the look's colors reach the host", () => {
    const t = setup({ inline: true, look: { accent: "#047857" }, colorScheme: "dark" });
    t.h.goTo("why");
    expect(t.title()).toBe("What should we fix?");
    // goTo the question on screen (the editor echoing onStep) keeps Back and the focus
    t.h.goTo("nps");
    t.pick("3");
    t.next();
    const field = t.$("input");
    t.h.goTo("use");
    expect(t.$("input")).toBe(field);
    expect([...t.root.querySelectorAll("button")].some((b) => b.textContent === "Back")).toBe(true);
    expect((document.querySelector("[data-ket-survey]") as HTMLElement).dataset.scheme).toBe(
      "dark",
    );
    expect([...t.root.querySelectorAll("style")].map((s) => s.textContent).join("")).toContain(
      "--ket-fb-accent:",
    );
    t.h.destroy();
    expect(document.querySelector("[data-ket-survey]")).toBeNull();
  });
});
