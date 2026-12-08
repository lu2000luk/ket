// The survey editor's UI Kit preview (roadmap #376, 19 §9.2): the template's entry and the kit's module come from
// ui_kit.preview_files' base path, the template mounts with its own __ket_mount and gets the survey, the step, the
// answers and the kit (with the built-in inputs as fallback); Next walks the questions and nothing is sent.
import { describe, expect, test, vi } from "vitest";
import { importer, mountKitPreview, type PreviewFiles } from "./kit-preview";

const files: PreviewFiles = {
  base: "/api/v1/ui-preview/tok/",
  items: [
    { ref: "uik_t", id: "uik_t", kind: "survey", descriptor: { js: "t.js", str: ["s.json", "x"] } },
    { ref: "uik_k", id: "uik_k", kind: "survey_kit", descriptor: { js: "k.js" } },
  ],
};

describe("mountKitPreview", () => {
  test("mounts the template with the kit and the questions; next moves the step", async () => {
    const seen: Record<string, unknown>[] = [];
    let actions: Record<string, (...a: unknown[]) => unknown> = {};
    let opts: Record<string, unknown> = {};
    const load = vi.spyOn(importer, "load").mockImplementation(async (url) =>
      url.endsWith("k.js")
        ? { default: { kind: "kit", inputs: { nps: () => Promise.resolve({}) }, custom: {} } }
        : {
            default: "T",
            __ket_mount: (_ui, o) => {
              opts = o;
              seen.push(o.props as Record<string, unknown>);
              actions = o.actions as typeof actions;
              return { update: (p) => void seen.push(p), unmount: () => {} };
            },
          },
    );
    vi.spyOn(globalThis, "fetch").mockResolvedValue(new Response('{"next":"Next"}'));
    const steps: string[] = [];
    const box = document.createElement("div");
    const h = await mountKitPreview(box, files, {
      template: "uik_t",
      kit: "uik_k",
      questions: [
        { id: "a", type: "nps", prompt: "A?" },
        { id: "b", type: "custom:color", prompt: "B?", settings: {} },
      ],
      description: null,
      look: { accent: "#047857" },
      onStep: (id) => steps.push(id),
    });
    expect(load.mock.calls.map((c) => c[0]).sort()).toEqual([
      "/api/v1/ui-preview/tok/k.js",
      "/api/v1/ui-preview/tok/t.js",
    ]);
    expect(opts.target).toBe(box);
    expect(opts.strings).toEqual({ next: "Next" });
    const first = seen[0] as {
      step: number;
      kit: Record<string, unknown>;
      survey: { questions: unknown[] };
    };
    expect(first.step).toBe(0);
    expect(first.survey.questions).toHaveLength(2);
    expect(Object.keys(first.kit.inputs as object)).toEqual(["nps"]);
    expect(typeof first.kit.fallback).toBe("function");
    actions.answer("a", 7);
    actions.next();
    expect(seen.at(-1)).toMatchObject({ step: 1, answers: { a: 7 } });
    expect(steps).toEqual(["b"]);
    h.goTo("a");
    expect(seen.at(-1)).toMatchObject({ step: 0 });
    h.destroy();
  });

  test("a template without a compiled version throws (the built-in preview shows)", async () => {
    await expect(
      mountKitPreview(
        document.createElement("div"),
        { base: "/x/", items: [{ ref: "t", id: "uik_t", kind: "survey", descriptor: null }] },
        { template: "uik_t", questions: [], description: null, look: null },
      ),
    ).rejects.toThrow("no compiled template");
  });
});
