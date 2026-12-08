// The built-in survey kit (19 §9.2, #376): this renderer's own inputs as the `fallback` of a UI Kit survey kit. A
// custom template renders each question with `<KitInput>`; a type the custom kit omits (or whose input fails to
// load) mounts here, in its own shadow root with the survey styles, themed by the template's `--ket-*` look tokens.
// Answers are the same values `createSurvey` submits (the same `field` builds them).
import { type SurveyStrings, surveyStrings } from "./i18n.ts";
import { SURVEY_CSS } from "./styles.ts";
import type { Answer, SurveyQuestion } from "./types.ts";
import { field } from "./widget.ts";

/** The props a kit input receives (`KitInputProps` of `@ket/ui-kit`, the parts this kit reads). */
export interface KitInputProps {
  question: SurveyQuestion;
  value: unknown;
  onChange(v: unknown): void;
  onCommit(): void;
  other?: { value?: string; onChange(text: string): void };
  env?: { locale?: string };
}

export interface KitHandle {
  update(p: KitInputProps): void;
  unmount(): void;
}

// the template's look tokens (inherited custom properties) over the survey's defaults
const TOKENS =
  ":host{display:block;--ket-fb-bg:var(--ket-surface,#fff);--ket-fb-fg:var(--ket-fg,#111827);" +
  "--ket-fb-muted:var(--ket-muted,#4b5563);--ket-fb-border:var(--ket-border,#6b7280);" +
  "--ket-fb-line:var(--ket-line,#e5e7eb);--ket-fb-accent:var(--ket-accent,#1d4ed8);" +
  "--ket-fb-accent-fg:var(--ket-accent-fg,#fff);--ket-fb-error:var(--ket-error,#b91c1c);" +
  "--ket-fb-radius:var(--ket-radius,10px);--ket-fb-font:var(--ket-font,system-ui,sans-serif);" +
  "font-family:var(--ket-fb-font);font-size:14px;color:var(--ket-fb-fg)}fieldset{margin:0}";

let seq = 0;

/**
 * The built-in kit as a `SurveyKit.fallback`: `(el, props) => {update, unmount}`. `strings` override the
 * locale's bundle (default the props' `env.locale`, else `navigator.language`).
 */
export function builtinKit(strings?: Partial<SurveyStrings>) {
  return (el: Element, p: KitInputProps): KitHandle => {
    const root = el.shadowRoot ?? el.attachShadow({ mode: "open" });
    const loc = p.env?.locale ?? (typeof navigator === "undefined" ? "en" : navigator.language);
    const s = surveyStrings(loc, strings);
    const style = document.createElement("style");
    style.textContent = SURVEY_CSS + TOKENS;
    let props = p;
    const build = () => {
      const q = props.question;
      const answers: Record<string, Answer> = {};
      if (props.value !== undefined && props.value !== null) answers[q.id] = props.value as Answer;
      if (props.other?.value) answers[`${q.id}.other`] = props.other.value;
      const control = field(
        q,
        s,
        answers,
        (v, go) => {
          props.onChange(v);
          if (go) props.onCommit();
        },
        (t) => props.other?.onChange(t),
        `kk${++seq}`,
      );
      // the template's prompt is outside this shadow root: name the control by itself
      control.removeAttribute("aria-labelledby");
      control.setAttribute("aria-label", q.prompt);
      root.replaceChildren(style, control);
    };
    build();
    return {
      // the control keeps its own state; a new question rebuilds it
      update(next) {
        const moved =
          next.question.id !== props.question.id || next.question.type !== props.question.type;
        props = next;
        if (moved) build();
      },
      unmount() {
        root.replaceChildren();
      },
    };
  };
}
