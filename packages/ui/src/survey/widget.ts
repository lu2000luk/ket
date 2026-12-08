// The framework-free survey renderer (06 §3.5): one question per step in a Shadow DOM card, floating in a page
// corner (the SDK's in-app survey) or inline in a container (a preview, the dashboard's "Take test survey"). The
// logic rules pick the next question; the last step on the path sends. Scales are radio groups (arrow keys move,
// a pointer click on a score moves on by itself), choices radios or checkboxes with Other (a text field) and an
// exclusive None, open text a textarea. Esc dismisses a floating survey.
import { type Look, lookCss, lookStrings, mergeLook } from "../look.ts";
import { type SurveyStrings, surveyStrings } from "./i18n.ts";
import { SURVEY_CSS } from "./styles.ts";
import {
  type Answer,
  type Answers,
  nextIndex,
  pathAnswers,
  type SurveyClient,
  type SurveyDef,
  type SurveyQuestion,
  scaleOf,
} from "./types.ts";

export interface SurveyOptions {
  /** Where the host element goes (default `document.body`). */
  container?: HTMLElement;
  /** Render in the container's flow instead of a floating card (previews, test runs). */
  inline?: boolean;
  /** The floating card's corner (default `look.trigger.position`, else bottom-right). */
  position?: "bottom-right" | "bottom-left" | "top-right" | "top-left";
  /** Default `navigator.language`; bundles: en, de, fr, es, it. */
  locale?: string;
  strings?: Partial<SurveyStrings>;
  /** The env's widget look (the feedback config's `look`) merged under `look`. */
  envLook?: Look | null;
  look?: Look;
  /** Default `look.scheme`, else "light"; "auto" follows `prefers-color-scheme`. */
  colorScheme?: "light" | "dark" | "auto";
  /** CSS variables set on the host (win over the look). */
  theme?: Record<string, string>;
  /** Focus the first control when shown (default: only inline). */
  autofocus?: boolean;
  /** Show the dismiss button (default true). */
  dismissible?: boolean;
  /** Start at this question (a preview following the editor). */
  start?: string;
  onSubmit?(answers: Answers): void;
  /** `answered`: false when dismissed before sending. */
  onClose?(answered: boolean): void;
  /** The shown question changed. */
  onStep?(questionId: string | null): void;
}

export interface SurveyHandle {
  /** Shows question `id` (answers kept). */
  goTo(id: string): void;
  close(): void;
  destroy(): void;
  readonly answers: Answers;
}

type Kid = Node | string | null | undefined | false;
function h<K extends keyof HTMLElementTagNameMap>(
  tag: K,
  attrs: Record<string, string | boolean | undefined | EventListener> = {},
  ...kids: Kid[]
): HTMLElementTagNameMap[K] {
  const el = document.createElement(tag);
  for (const [k, v] of Object.entries(attrs)) {
    if (typeof v === "function") el.addEventListener(k.slice(2), v);
    else if (v !== undefined && v !== false) el.setAttribute(k, v === true ? "" : v);
  }
  for (const k of kids) if (k) el.append(k);
  return el;
}

const fill = (t: string, vars: Record<string, string | number>) =>
  t.replace(/\{(\w+)\}/g, (m, k) => (k in vars ? String(vars[k]) : m));

let seq = 0;

export function createSurvey(
  survey: SurveyDef,
  client: SurveyClient,
  o: SurveyOptions = {},
): SurveyHandle {
  const qs = survey.questions;
  const loc = o.locale ?? (typeof navigator === "undefined" ? "en" : navigator.language);
  const lk = mergeLook(o.envLook, o.look);
  const s = surveyStrings(loc, {
    ...(lookStrings(lk, loc) as Partial<SurveyStrings>),
    ...o.strings,
  });
  const scheme = o.colorScheme ?? lk.scheme ?? "light";
  const uid = `ks${++seq}`;

  const host = h("div", { "data-ket-survey": true, "data-ket-no-capture": true });
  host.dataset.scheme = scheme;
  for (const [k, v] of Object.entries(o.theme ?? {})) host.style.setProperty(k, v);
  const root = host.attachShadow({ mode: "open" });
  root.append(
    h("style", {}, SURVEY_CSS),
    h("style", {}, lookCss(lk, { sel: ":host([data-scheme])", p: "ket-fb", scheme })),
  );
  const pos = o.position ?? lk.trigger?.position ?? "bottom-right";
  const card = h("div", {
    class: o.inline
      ? "card inline"
      : `card float${pos.endsWith("left") ? " left" : ""}${pos.startsWith("top") ? " top" : ""}`,
    role: o.inline ? "group" : "dialog",
    "aria-modal": o.inline ? undefined : "false",
    "aria-labelledby": `${uid}-q`,
  });
  root.append(card);
  (o.container ?? document.body).append(host);

  const answers: Answers = {};
  /** The indexes shown so far (Back walks it). */
  const trail: number[] = [];
  let closed = false;
  let sent = false;
  // the question on screen (-1: none, e.g. the thanks card); goTo to it keeps Back, progress and focus
  let cur = -1;

  const close = (answered: boolean) => {
    if (closed) return;
    closed = true;
    host.remove();
    o.onClose?.(answered);
  };

  card.addEventListener("keydown", (e) => {
    if (e.key === "Escape" && !o.inline && o.dismissible !== false) {
      e.preventDefault();
      close(sent);
    }
  });

  const dismiss = () =>
    o.dismissible === false
      ? null
      : h(
          "button",
          { type: "button", class: "x", "aria-label": s.dismiss, onclick: () => close(sent) },
          "×",
        );

  const set = (id: string, v: Answer | undefined) => {
    if (v === undefined || v === "" || (Array.isArray(v) && v.length === 0)) delete answers[id];
    else answers[id] = v;
  };

  /** The step of question `i`: its control, then Back / Next or Submit. */
  const step = (i: number) => {
    const q = qs[i];
    o.onStep?.(q.id);
    const err = h("p", { class: "err", role: "alert" });
    const last = () => nextIndex(qs, i, answers) === -1;
    const next = h("button", { type: "submit", class: "primary" }, last() ? s.submit : s.next);
    const relabel = () => {
      next.textContent = last() ? s.submit : s.next;
    };
    const advance = async () => {
      if (q.required && answers[q.id] === undefined) {
        err.textContent = s.required;
        (card.querySelector("input,textarea") as HTMLElement | null)?.focus();
        return;
      }
      err.textContent = "";
      const j = nextIndex(qs, i, answers);
      if (j >= 0) {
        trail.push(i);
        render(j, true);
        return;
      }
      next.disabled = true;
      next.textContent = s.sending;
      try {
        const out = pathAnswers(qs, answers);
        await client.submit(survey, out);
        sent = true;
        o.onSubmit?.(out);
        o.onStep?.(null);
        thanks();
      } catch (x) {
        const status = (x as { status?: number })?.status;
        err.textContent = status === 429 ? s.rateLimited : s.failed;
        next.disabled = false;
        relabel();
      }
    };
    const control = field(
      q,
      s,
      answers,
      (v, go) => {
        set(q.id, v);
        err.textContent = "";
        relabel();
        if (go) void advance();
      },
      (t) => set(`${q.id}.other`, t || undefined),
      uid,
    );
    const total = qs.length;
    const n = trail.length + 1;
    const form = h(
      "form",
      {
        novalidate: true,
        onsubmit: (e: Event) => {
          e.preventDefault();
          void advance();
        },
      },
      h(
        "div",
        {
          class: "bar",
          role: "progressbar",
          "aria-label": fill(s.progress, { n, total }),
          "aria-valuemin": "0",
          "aria-valuemax": String(total),
          "aria-valuenow": String(Math.min(n, total)),
        },
        h("i", { style: `width:${Math.round(((i + 1) * 100) / total)}%` }),
      ),
      h(
        "h2",
        { id: `${uid}-q` },
        q.prompt,
        q.required && h("span", { class: "req", "aria-hidden": "true" }, " *"),
      ),
      i === 0 && survey.description ? h("p", {}, survey.description) : null,
      control,
      err,
      h(
        "div",
        { class: "actions" },
        trail.length > 0 &&
          h(
            "button",
            { type: "button", onclick: () => render(trail.pop() as number, true) },
            s.back,
          ),
        next,
      ),
    );
    return form;
  };

  const thanks = () => {
    cur = -1;
    const btn = h(
      "button",
      { type: "button", class: "primary", onclick: () => close(true) },
      s.close,
    );
    card.replaceChildren(
      ...([
        dismiss(),
        h("div", { class: "done", role: "status" }, h("h2", { id: `${uid}-q` }, s.thanks)),
        !o.inline && h("div", { class: "actions" }, btn),
      ].filter(Boolean) as Node[]),
    );
    if (!o.inline) btn.focus();
  };

  const render = (i: number, focus: boolean) => {
    if (closed) return;
    cur = i;
    card.replaceChildren(...([dismiss(), step(i)].filter(Boolean) as Node[]));
    if (focus)
      (card.querySelector("input,textarea,button[type=submit]") as HTMLElement | null)?.focus();
  };

  const start = Math.max(
    0,
    qs.findIndex((q) => q.id === o.start),
  );
  if (qs.length) render(start, o.autofocus ?? !!o.inline);

  return {
    goTo(id) {
      const i = qs.findIndex((q) => q.id === id);
      if (i < 0 || closed || i === cur) return;
      trail.length = 0;
      render(i, false);
    },
    close: () => close(sent),
    destroy() {
      closed = true;
      host.remove();
    },
    get answers() {
      return { ...answers };
    },
  };
}

/** The answer control of question `q`; `change(v, go)` reports a new answer (`go`: move on now). */
export function field(
  q: SurveyQuestion,
  s: SurveyStrings,
  answers: Answers,
  change: (v: Answer | undefined, go: boolean) => void,
  other: (text: string) => void,
  uid: string,
): HTMLElement {
  const name = `${uid}-${q.id}`;
  const scale = scaleOf(q);
  if (scale) {
    const stars = q.type === "rating" && q.display === "stars";
    const cur = answers[q.id];
    const marks: HTMLElement[] = [];
    const paint = (v: number | undefined) => {
      if (stars)
        for (const [k, m] of marks.entries())
          m.classList.toggle("on", v !== undefined && scale[k] <= v);
    };
    const group = h(
      "fieldset",
      // named by the visible h2, so the prompt is not read twice
      { "aria-labelledby": `${uid}-q` },
      h(
        "div",
        { class: stars ? "scale stars" : "scale" },
        ...scale.map((v) => {
          const r = h("input", {
            type: "radio",
            name,
            value: String(v),
            "aria-label": stars ? fill(s.stars, { n: v }) : String(v),
          });
          r.checked = cur === v;
          // a pointer click on a score moves on; arrow keys only select
          r.addEventListener("click", (e) => {
            if ((e as MouseEvent).detail > 0) change(v, true);
          });
          r.addEventListener("change", () => {
            paint(v);
            change(v, false);
          });
          const mark = h("span", { "aria-hidden": "true" }, stars ? "★" : String(v));
          marks.push(mark);
          return h("label", {}, r, mark);
        }),
      ),
      (q.low_label || q.high_label) &&
        h(
          "div",
          { class: "ends", "aria-hidden": "true" },
          h("span", {}, q.low_label ?? ""),
          h("span", {}, q.high_label ?? ""),
        ),
    );
    paint(typeof cur === "number" ? cur : undefined);
    return group;
  }

  // a custom kit type (19 §9.2) without its kit: a text field, read as JSON when it parses
  if (q.type.startsWith("custom:")) {
    const input = h("input", { type: "text", "aria-labelledby": `${uid}-q` });
    const cur = answers[q.id];
    input.value = cur === undefined ? "" : typeof cur === "string" ? cur : JSON.stringify(cur);
    input.addEventListener("input", () => {
      const t = input.value.trim();
      let v: Answer | undefined = t || undefined;
      try {
        if (t) v = JSON.parse(t);
      } catch {
        // plain text
      }
      change(v, false);
    });
    return input;
  }

  if (q.type === "open_text") {
    const ta = h("textarea", {
      rows: "3",
      maxlength: "2000",
      "aria-labelledby": `${uid}-q`,
      placeholder: q.placeholder ?? s.answer,
    });
    ta.value = typeof answers[q.id] === "string" ? (answers[q.id] as string) : "";
    ta.addEventListener("input", () => change(ta.value.trim() || undefined, false));
    return ta;
  }

  // single_choice / multi_choice
  const multi = q.type === "multi_choice";
  const opts = [
    ...(q.choices ?? []),
    ...(q.other ? [{ value: "other", label: s.other }] : []),
    ...(multi && q.none ? [{ value: "none", label: s.none }] : []),
  ];
  const cur = answers[q.id];
  const picked = new Set(Array.isArray(cur) ? cur : typeof cur === "string" ? [cur] : []);
  const text = h("input", {
    type: "text",
    maxlength: "500",
    "aria-label": s.otherPlaceholder,
    placeholder: s.otherPlaceholder,
    hidden: !picked.has("other"),
  });
  text.value =
    typeof answers[`${q.id}.other`] === "string" ? (answers[`${q.id}.other`] as string) : "";
  text.addEventListener("input", () => other(text.value.trim()));
  const inputs: HTMLInputElement[] = [];
  const sync = () => {
    for (const i of inputs) i.checked = picked.has(i.value);
    text.hidden = !picked.has("other");
    const v = [...opts.map((c) => c.value).filter((x) => picked.has(x))];
    change(multi ? v : v[0], false);
  };
  const list = h(
    "div",
    { class: "opts" },
    ...opts.map((c) => {
      const i = h("input", { type: multi ? "checkbox" : "radio", name, value: c.value });
      i.checked = picked.has(c.value);
      inputs.push(i);
      i.addEventListener("change", () => {
        if (!multi) picked.clear();
        if (i.checked) {
          // "None of these" is exclusive
          if (c.value === "none") picked.clear();
          else picked.delete("none");
          picked.add(c.value);
        } else picked.delete(c.value);
        sync();
        if (c.value === "other" && i.checked) text.focus();
      });
      return h("label", { class: "opt" }, i, h("span", {}, c.label));
    }),
  );
  return h("fieldset", { "aria-labelledby": `${uid}-q` }, list, text);
}
