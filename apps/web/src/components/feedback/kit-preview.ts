// The survey editor's preview with a UI Kit template and kit (19 §9.2, #376): `ui_kit.preview_files` returns the
// items' descriptors and a short-lived member-only base path; the template's entry is imported from it and mounted
// with its own `__ket_mount` (as the SDK does), the kit's module is its `kit`, and `@ket/ui/survey`'s inputs are
// the fallback for the types the kit omits. The answers stay here: a preview sends nothing.
import { derive, type Look } from "@ket/ui/look";
import type { Question } from "@/lib/feedback";

interface Descriptor {
  js: string;
  css?: string;
  str?: [string, string];
  locale?: string;
  dir?: "ltr" | "rtl";
  motion?: { enter?: string; exit?: string };
  sandbox?: string;
}
export interface PreviewFiles {
  base: string;
  items: { ref: string; id: string; kind: string; descriptor: Descriptor | null }[];
}
type Mounted = { update(p: Record<string, unknown>): void; unmount(): Promise<void> | void };
type Module = {
  default?: unknown;
  __ket_mount?: (ui: unknown, o: Record<string, unknown>) => Mounted;
};

export interface KitPreviewHandle {
  goTo(id: string): void;
  destroy(): void;
}

/** Imports `base + file` (an indirection so tests can stub the dynamic import). */
export const importer = {
  load: (url: string) => import(/* @vite-ignore */ url) as Promise<Module>,
};

const text = async (url: string) => {
  const r = await fetch(url);
  if (!r.ok) throw new Error(`HTTP ${r.status}`);
  return r.text();
};

const tokens = (look: Look, dark: boolean) => {
  const t = derive(look, dark);
  return {
    surface: t.bg,
    fg: t.fg,
    muted: t.muted,
    border: t.border,
    line: t.line,
    accent: t.accent,
    accentFg: t["accent-fg"],
    error: t.error,
    backdrop: dark ? "rgb(0 0 0/.6)" : "rgb(0 0 0/.4)",
  };
};

/** The kit runtime's look input from the env's widget look (the SDK's `uiLook`, 19 §13.3). */
export const uiLook = (l: Look | null | undefined) => {
  const look = l ?? {};
  return {
    light: tokens(look, false),
    dark: tokens(look, true),
    scheme: look.scheme ?? "auto",
    radius: look.radius ?? 12,
    font: look.font ?? "system-ui,sans-serif",
  };
};

const empty = (v: unknown) => v === undefined || v === "" || (Array.isArray(v) && v.length === 0);

/**
 * Mounts `questions` in `box` with the template (and kit) of `files`. Throws when the template has no compiled
 * version or fails to load (the caller shows the built-in preview).
 */
export async function mountKitPreview(
  box: HTMLElement,
  files: PreviewFiles,
  o: {
    template: string;
    kit?: string;
    questions: Question[];
    description: string | null;
    look: Look | null | undefined;
    start?: string;
    onStep?: (id: string) => void;
  },
): Promise<KitPreviewHandle> {
  const pick = (id?: string) => files.items.find((i) => i.id === id)?.descriptor ?? null;
  const td = pick(o.template);
  if (!td) throw new Error("no compiled template");
  const kd = pick(o.kit);
  const [mod, css, strings, kitMod, survey] = await Promise.all([
    importer.load(files.base + td.js),
    td.css ? text(files.base + td.css) : undefined,
    td.str ? text(files.base + td.str[0]).then((s) => JSON.parse(s)) : {},
    kd ? importer.load(files.base + kd.js).catch(() => undefined) : undefined,
    import("@ket/ui/survey"),
  ]);
  if (typeof mod.__ket_mount !== "function") throw new Error("no mount");
  const qs = o.questions;
  const answers: Record<string, unknown> = {};
  const trail: number[] = [];
  let step = Math.max(
    0,
    qs.findIndex((q) => q.id === o.start),
  );
  let error: string | undefined;
  const kit = {
    kind: "kit",
    inputs: {},
    custom: {},
    ...((kitMod?.default as object | undefined) ?? {}),
    fallback: survey.builtinKit(),
  };
  const def = { id: "preview", description: o.description, questions: qs };
  const props = () => ({ survey: def, step, answers: { ...answers }, kit, error });
  let m: Mounted | undefined;
  const render = () => m?.update(props());
  const go = (i: number) => {
    step = i;
    error = undefined;
    o.onStep?.(qs[i].id);
    render();
  };
  const actions = {
    answer(id: string, v: unknown) {
      if (empty(v)) delete answers[id];
      else answers[id] = v;
      error = undefined;
      render();
    },
    next() {
      const q = qs[step];
      if (q?.required && answers[q.id] === undefined) {
        error = "required";
        return render();
      }
      const j = survey.nextIndex(
        qs as Parameters<typeof survey.nextIndex>[0],
        step,
        answers as never,
      );
      if (j >= 0) {
        trail.push(step);
        go(j);
      }
    },
    back() {
      if (trail.length) go(trail.pop() as number);
    },
    async submit() {},
    dismiss() {},
    close() {},
  };
  const dark =
    typeof matchMedia === "function" && matchMedia("(prefers-color-scheme: dark)").matches;
  m = mod.__ket_mount(mod.default, {
    target: box,
    css,
    look: uiLook(o.look),
    strings,
    env: {
      locale: td.locale ?? "en",
      dir: td.dir ?? "ltr",
      scheme: dark ? "dark" : "light",
      reducedMotion: false,
      device: "desktop",
      platform: "web",
    },
    motion: td.motion,
    props: props(),
    actions,
  });
  return {
    goTo(id) {
      const i = qs.findIndex((q) => q.id === id);
      if (i >= 0 && i !== step) {
        trail.length = 0;
        step = i;
        error = undefined;
        render();
      }
    },
    destroy() {
      void m?.unmount();
      m = undefined;
    },
  };
}
