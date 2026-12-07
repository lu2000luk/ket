// Survey kits (roadmap #376, 19 §9.2): the built-in kit (`builtinKit`, the fallback of every UI Kit kit) answers
// every question type with the same values `createSurvey` submits, and the kit runtime (`kit.js` of @ket/ui-kit)
// renders a kit's own inputs for the types it maps, its custom types, and the built-in kit for the rest.
import { afterEach, describe, expect, test } from "vitest";
import {
  kit,
  kitProps,
  mountKitInput,
  setSurvey,
} from "../../../server/priv/ui_kit/ket-ui-kit/kit.js";
import {
  type Answers,
  builtinKit,
  createSurvey,
  type SurveyQuestion,
} from "../src/survey/index.ts";

const choices = [
  { value: "web", label: "Web" },
  { value: "ios", label: "iOS" },
];

// each type with the user's action on its control
const CASES: [SurveyQuestion, (root: ParentNode) => void][] = [
  [{ id: "q", type: "nps", prompt: "?" }, (r) => pick(r, "9")],
  [{ id: "q", type: "csat", prompt: "?" }, (r) => pick(r, "4")],
  [{ id: "q", type: "ces", prompt: "?" }, (r) => pick(r, "2")],
  [{ id: "q", type: "rating", prompt: "?", scale: 7, display: "stars" }, (r) => pick(r, "6")],
  [{ id: "q", type: "single_choice", prompt: "?", choices }, (r) => pick(r, "ios")],
  [
    { id: "q", type: "single_choice", prompt: "?", choices, other: true },
    (r) => {
      pick(r, "other");
      type(r, "input[type=text]", "Android");
    },
  ],
  [
    { id: "q", type: "multi_choice", prompt: "?", choices, none: true },
    (r) => {
      pick(r, "web");
      pick(r, "ios");
    },
  ],
  [
    { id: "q", type: "multi_choice", prompt: "?", choices, none: true },
    (r) => {
      pick(r, "web");
      pick(r, "none");
    },
  ],
  [{ id: "q", type: "open_text", prompt: "?" }, (r) => type(r, "textarea", "  Fast  ")],
];

function pick(root: ParentNode, value: string) {
  const i = root.querySelector<HTMLInputElement>(`input[value="${value}"]`);
  if (!i) throw new Error(`no input ${value}`);
  i.checked = true;
  i.dispatchEvent(new Event("change"));
}

function type(root: ParentNode, sel: string, text: string) {
  const el = root.querySelector<HTMLInputElement | HTMLTextAreaElement>(sel);
  if (!el) throw new Error(`no ${sel}`);
  el.value = text;
  el.dispatchEvent(new Event("input"));
}

afterEach(() => {
  document.body.replaceChildren();
  setSurvey(null);
});

/** What the built-in renderer submits after `act`. */
async function viaRenderer(q: SurveyQuestion, act: (r: ParentNode) => void): Promise<Answers> {
  const box = document.createElement("div");
  document.body.append(box);
  let sent: Answers | undefined;
  createSurvey(
    { id: "s", questions: [q] },
    {
      submit: async (_s, a) => {
        sent = a;
      },
    },
    { container: box, inline: true },
  );
  const root = (box.firstElementChild as HTMLElement).shadowRoot as ShadowRoot;
  act(root);
  root.querySelector("form")?.dispatchEvent(new Event("submit", { cancelable: true }));
  await new Promise((r) => setTimeout(r, 0));
  if (!sent) throw new Error("nothing sent");
  return sent;
}

/** What the built-in kit answers after `act` (the kit input mounted the way KitInput mounts it). */
function viaKit(q: SurveyQuestion, act: (r: ParentNode) => void): Answers {
  const answers: Answers = {};
  const el = document.createElement("div");
  document.body.append(el);
  const answer = (id: string, v: unknown) => {
    if (v === undefined) delete answers[id];
    else answers[id] = v as Answers[string];
  };
  const k = { ...kit({}, {}), fallback: builtinKit() } as ReturnType<typeof kit>;
  mountKitInput(el, {
    question: q as never,
    kit: k,
    survey: { id: "s", questions: [q] },
    answers,
    actions: { answer, next() {} },
  } as never);
  act(el.shadowRoot as ShadowRoot);
  return answers;
}

describe("the built-in kit", () => {
  test.each(CASES.map(([q, act], i) => [`${i}: ${q.type}`, q, act] as const))(
    "answers %s as the built-in renderer submits it",
    async (_name, q, act) => {
      expect(viaKit(q, act)).toEqual(await viaRenderer(q, act));
    },
  );
});

describe("the kit runtime", () => {
  const types = ["nps", "csat", "ces", "rating", "single_choice", "multi_choice", "open_text"];
  const input = (name: string) => async () => ({ default: name });

  // a kit that restyles three inputs and adds a custom type; the rest falls back
  const mounted: string[] = [];
  const own = kit(
    { nps: input("Nps"), csat: input("Csat"), open_text: input("Text") },
    { "color-pick": { load: input("Color"), label: "Color" } },
    (c, el) => {
      mounted.push(String(c));
      el.textContent = `own:${c}`;
      return { update() {}, unmount() {} };
    },
  );
  own.fallback = (el, p) => {
    el.textContent = `builtin:${p.question.type}`;
    return { update() {}, unmount() {} };
  };

  test("a kit overriding three inputs falls back to the built-in kit for the rest", async () => {
    const shown: Record<string, string> = {};
    for (const t of [...types, "custom:color-pick", "custom:unknown"]) {
      const el = document.createElement("div");
      mountKitInput(el, { question: { id: "q", type: t, prompt: "?" }, kit: own } as never);
      await new Promise((r) => setTimeout(r, 0));
      shown[t] = el.textContent ?? "";
    }
    expect(shown).toEqual({
      nps: "own:Nps",
      csat: "own:Csat",
      ces: "builtin:ces",
      rating: "builtin:rating",
      single_choice: "builtin:single_choice",
      multi_choice: "builtin:multi_choice",
      open_text: "own:Text",
      "custom:color-pick": "own:Color",
      "custom:unknown": "builtin:custom:unknown",
    });
  });

  test("an input that fails to load falls back; a new question remounts", async () => {
    const broken = kit({ nps: () => Promise.reject(new Error("404")) }, {});
    broken.fallback = (el, p) => {
      el.textContent = `builtin:${p.question.id}`;
      return { update() {}, unmount() {} };
    };
    const el = document.createElement("div");
    const h = mountKitInput(el, {
      question: { id: "a", type: "nps", prompt: "?" },
      kit: broken,
    } as never);
    await new Promise((r) => setTimeout(r, 0));
    expect(el.textContent).toBe("builtin:a");
    h.update({ question: { id: "b", type: "ces", prompt: "?" }, kit: broken } as never);
    expect(el.textContent).toBe("builtin:b");
  });

  test("KitInput props come from the survey on screen", () => {
    const calls: unknown[][] = [];
    setSurvey({
      survey: { id: "s", questions: [] },
      answers: { q: 3, "q.other": "x" },
      kit: own,
      actions: {
        answer: (...a: unknown[]) => calls.push(["answer", ...a]),
        next: () => calls.push(["next"]),
      },
    });
    const p = kitProps({ question: { id: "q", type: "nps", prompt: "?" } } as never);
    expect(p.value).toBe(3);
    expect(p.other.value).toBe("x");
    expect(p.kit).toBe(own);
    expect(p.ids.label).toBe("ket-q-q-label");
    p.onChange(5);
    p.other.onChange("");
    p.onCommit();
    expect(calls).toEqual([["answer", "q", 5], ["answer", "q.other", undefined], ["next"]]);
  });
});
