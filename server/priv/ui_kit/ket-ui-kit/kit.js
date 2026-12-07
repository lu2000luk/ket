// @ket/ui-kit survey kits (19 §9, #376), imported by runtime.js; no imports so it is testable on its own. A kit
// is `kit(inputs, custom, mount)`: question type => lazy input module, custom types (`custom:<name>`) with their
// schemas, and `mount` (the kit's own runtime family's mountComponent, so a kit renders with its own Preact or
// React even under a template of the other family). `fallback(el, props)` is the built-in kit (the SDK and the
// dashboard pass `@ket/ui/survey`'s inputs): types the kit omits, or whose input fails to load, render with it.

/** A survey kit: question type => lazy input module, custom types with their schemas, the kit's mount. */
export function kit(inputs, custom, mount) {
  return { kind: "kit", inputs: inputs || {}, custom: custom || {}, mount };
}

// the props of the survey on screen: <KitInput question={q} /> reads its kit, answers and actions from them
// shortcut: one custom survey is shown at a time (the SDK's rule); a second one would need a context per root
let active = null;

/** Sets the survey props KitInput reads (mountUi calls it for every render of a survey UI). */
export function setSurvey(p) {
  active = p && p.survey ? p : active;
}

/** The KitInputProps of one question: `p` (question, and any override) over the survey on screen. */
export function kitProps(p) {
  const s = (p && p.survey ? p : active) || {};
  const q = p.question;
  const id = q && q.id;
  const answers = p.answers || s.answers || {};
  const act = p.actions || s.actions || {};
  const base = `ket-q-${id}`;
  return {
    question: q,
    value: "value" in p ? p.value : answers[id],
    onChange: p.onChange || ((v) => act.answer && act.answer(id, v)),
    // a committed answer (a click on a score) moves on, as the built-in renderer does
    onCommit: p.onCommit || (() => act.next && act.next()),
    error: p.error,
    ids: p.ids || { label: `${base}-label`, description: `${base}-desc`, error: `${base}-err` },
    other: {
      value: answers[`${id}.other`],
      onChange: (t) => act.answer && act.answer(`${id}.other`, t || undefined),
    },
    look: p.look || s.look || {},
    strings: p.strings || s.strings || {},
    env: p.env || s.env || {},
    kit: p.kit || s.kit,
  };
}

/** The loader of `type` in kit `k`: a built-in type's input, or a `custom:<name>` type's component. */
export function loaderOf(k, type) {
  if (!k || typeof type !== "string") return null;
  if (type.startsWith("custom:")) {
    const c = k.custom && k.custom[type.slice(7)];
    return c && typeof c.load === "function" ? c.load : null;
  }
  const l = k.inputs && k.inputs[type];
  return typeof l === "function" ? l : null;
}

const none = (el) => ({
  update() {},
  unmount() {
    el.replaceChildren();
  },
});

/**
 * Mounts the kit input of `p.question` in `el` (19 §9.2): the kit's input for the type, else the built-in kit's
 * (`kit.fallback`); `mount` renders a component when the kit names none. Returns `{update, unmount}`; a new
 * question or type remounts.
 */
export function mountKitInput(el, p, mount) {
  let props = kitProps(p);
  let cur = null;
  let gen = 0;
  const fallback = () => {
    const k = props.kit;
    return k && typeof k.fallback === "function" ? k.fallback(el, props) : none(el);
  };
  const start = () => {
    const g = ++gen;
    const k = props.kit;
    const load = loaderOf(k, props.question && props.question.type);
    if (!load) {
      cur = fallback();
      return;
    }
    Promise.resolve()
      .then(load)
      .then(
        (m) => {
          if (g !== gen) return;
          const by = (k && k.mount) || mount;
          cur = m && m.default && by ? by(m.default, el, props) : fallback();
        },
        () => {
          if (g === gen) cur = fallback();
        },
      );
  };
  start();
  return {
    update(next) {
      const n = kitProps(next);
      const moved =
        !n.question ||
        !props.question ||
        n.question.id !== props.question.id ||
        n.question.type !== props.question.type ||
        n.kit !== props.kit;
      props = n;
      if (moved) {
        if (cur) cur.unmount();
        cur = null;
        el.replaceChildren();
        start();
      } else if (cur) cur.update(props);
    },
    unmount() {
      gen++;
      if (cur) cur.unmount();
      cur = null;
    },
  };
}
