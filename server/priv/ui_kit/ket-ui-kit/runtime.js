// @ket/ui-kit/runtime (19 §3, §6.5, §7.3): the kit runtime, one shared chunk per runtime family. The UI compiler
// (Ket.UiKit.Compile) keeps `@ket/ui-kit` external, links it to this module's content-hashed chunk and gives every
// shown item an entry that re-exports `mountUi` as `__ket_mount`, so the SDK loader mounts an item with the same
// runtime instance the item renders with. `@ket/ui-kit/render` is generated per family (preact: h + render, react:
// createElement + createRoot). Here: the mount (Shadow DOM with constructed stylesheets, or the document of the
// iframe host page), look tokens as --ket-* properties, strings, dir, the focus trap of modal kinds, reduced motion,
// motion presets, the HTML snippet binder and the action bridge.
import { Host, h, mountComponent } from "@ket/ui-kit/render";
import { kit, kitProps, mountKitInput, setSurvey } from "./kit.js";

export { kit, kitProps, mountKitInput };

export const KIT_RUNTIME = 2;

/** An HTML snippet UI: the sanitized markup (asset URLs already content-hashed) and its behaviour modules. */
export function htmlUi(html, behaviours) {
  return { kind: "html", html, behaviours: behaviours || [] };
}

// a kit made by an older compiler or a test has no mount: this family's renders it
const kitMount = (el, p) => mountKitInput(el, p, mountComponent);

/**
 * Renders the kit input of `props.question` (19 §9.1): the survey's kit's input for its type, else the built-in
 * kit's. The value, onChange and kit come from the survey on screen unless given.
 */
export function KitInput(props) {
  return h(Host, { mount: kitMount, args: props });
}

// --- motion presets (19 §13.4): [keyframes, ms, easing]; exits run reversed and faster -----------------------
const up = (y, s) => [
  { opacity: 0, transform: `translateY(${y}px) scale(${s})` },
  { opacity: 1, transform: "none" },
];
export const presets = {
  none: null,
  fade: [[{ opacity: 0 }, { opacity: 1 }], 160, "ease-out"],
  "fade-fast": [[{ opacity: 0 }, { opacity: 1 }], 110, "ease-out"],
  slide: [up(8, 1), 200, "cubic-bezier(.2,.8,.2,1)"],
  scale: [up(0, 0.96), 180, "cubic-bezier(.2,.8,.2,1)"],
  "spring-subtle": [up(6, 0.98), 320, "cubic-bezier(.34,1.3,.64,1)"],
  "spring-bouncy": [up(10, 0.94), 420, "cubic-bezier(.34,1.56,.64,1)"],
  sheet: [
    [{ transform: "translateY(100%)" }, { transform: "none" }],
    280,
    "cubic-bezier(.32,.72,0,1)",
  ],
};

/** A damped spring from 0 to 1 as a CSS `linear()` easing and its settle time in ms. */
export function springEasing({ stiffness = 170, damping = 26, mass = 1 } = {}) {
  let x = 0;
  let v = 0;
  const dt = 1 / 120;
  const pts = [0];
  let t = 0;
  for (; t < 3; t += dt) {
    v += ((-stiffness * (x - 1) - damping * v) / mass) * dt;
    x += v * dt;
    pts.push(x);
    if (Math.abs(x - 1) < 0.001 && Math.abs(v) < 0.01) break;
  }
  const step = Math.max(1, Math.floor(pts.length / 48));
  const keep = pts.filter((_, i) => i % step === 0);
  keep.push(1);
  return [
    `linear(${keep.map((p) => Math.round(p * 1000) / 1000).join(",")})`,
    Math.round(t * 1000),
  ];
}

/** A preset name, or {preset, duration, easing, spring: {stiffness, damping, mass}, stagger} from the curve editor. */
export function motionSpec(m) {
  if (typeof m === "string") return presets[m] || null;
  if (!m || typeof m !== "object") return null;
  const base = presets[m.preset || "fade"];
  if (!base) return null;
  const [easing, ms] = m.spring ? springEasing(m.spring) : [m.easing || base[2], base[1]];
  return [base[0], m.duration || ms, easing, m.stagger || 0];
}

/** Runs motion `name` on `el` (`out`: reversed, 0.7× the time); resolves when done or at once without motion. */
export function animate(el, name, out, reduced) {
  const p = motionSpec(name);
  if (!p || reduced || !el || typeof el.animate !== "function") return Promise.resolve();
  const [frames, ms, easing, stagger] = p;
  const kf = out ? [...frames].reverse() : frames;
  const duration = out ? Math.round(ms * 0.7) : ms;
  const a = el.animate(kf, { duration, easing, fill: "both" });
  // lists marked data-ket-list: their children follow one after another
  if (stagger && !out)
    el.querySelectorAll("[data-ket-list] > *").forEach((c, i) => {
      c.animate(kf, { duration, easing, delay: (i + 1) * stagger, fill: "both" });
    });
  return a.finished.then(
    () => {},
    () => {},
  );
}

// --- paths and the binder's expression grammar (19 §6.5): no eval -------------------------------------------
const seg = /[^.[\]]+/g;
export function get(scope, path) {
  let v = scope;
  for (const k of String(path).match(seg) || []) {
    if (v == null || k === "__proto__" || k === "constructor" || k === "prototype")
      return undefined;
    v = v[k];
  }
  return v;
}

const lit = (t, scope) => {
  if (/^-?\d+(\.\d+)?$/.test(t)) return Number(t);
  if (/^(['"]).*\1$/.test(t)) return t.slice(1, -1);
  if (t === "true") return true;
  if (t === "false") return false;
  if (t === "null") return null;
  return get(scope, t);
};

// loose like Liquid's: "2" == 2
const cmp = {
  // biome-ignore lint/suspicious/noDoubleEquals: loose comparison on purpose
  "==": (a, b) => a == b,
  // biome-ignore lint/suspicious/noDoubleEquals: loose comparison on purpose
  "!=": (a, b) => a != b,
  ">": (a, b) => a > b,
  "<": (a, b) => a < b,
  ">=": (a, b) => a >= b,
  "<=": (a, b) => a <= b,
};

/** `a.b == 'x' && !c || d > 2`: paths, literals, ! and the comparisons; && binds tighter than ||. */
export function test(expr, scope) {
  return String(expr)
    .split("||")
    .some((any) =>
      any.split("&&").every((part) => {
        const m = /^\s*(!?)\s*(.+?)\s*(?:(==|!=|>=|<=|>|<)\s*(.+?)\s*)?$/.exec(part);
        if (!m) return false;
        const v = m[3] ? cmp[m[3]](lit(m[2], scope), lit(m[4], scope)) : !!lit(m[2], scope);
        return m[1] ? !v : v;
      }),
    );
}

const mustache = /\{\{\s*([^}]+?)\s*\}\}/g;
const fill = (text, scope) =>
  text.replace(mustache, (_, p) => {
    const v = get(scope, p);
    return v == null ? "" : String(v);
  });
const urlAttr = /^(href|src|action|formaction|xlink:href|poster|data)$/i;
// props carry end-user data: never bound into attributes the browser runs as code
const codeAttr = /^(on.*|srcdoc|style)$/i;
const safeUrl = (v) => /^(https?:|mailto:|\.\/|\/(?!\/)|#)/i.test(v.trim());

/**
 * Binds an HTML snippet into `root` (19 §6.5): `{{ path }}` text and attribute bindings, `data-ket-each` on a
 * `<template>` (`data-ket-as`, default `item`; `index`), `data-ket-if`, `data-ket-action` (click, or submit on a
 * form with its fields as the argument; `data-ket-arg`), `data-ket-input` (an answer), `data-ket-kit` (the kit input of a question id, or `current` for the step's, 19 §9.1), `data-ket-motion`.
 * Returns `update(props)`.
 */
export function bindHtml(root, html, props) {
  const tpl = document.createElement("template");
  tpl.innerHTML = html;
  let current = props;
  const binds = [];
  const scopeOf = (local) => (local ? Object.assign(Object.create(null), current, local) : current);

  const walk = (node, local) => {
    if (node.nodeType === 3) {
      if (node.data.includes("{{")) {
        const t = node.data;
        binds.push(() => {
          node.data = fill(t, scopeOf(local));
        });
      }
      return;
    }
    if (node.nodeType !== 1 && node.nodeType !== 11) return;
    const el = node;
    if (el.nodeType === 1) {
      if (el.tagName === "TEMPLATE" && el.hasAttribute("data-ket-each")) return each(el, local);
      for (const a of [...el.attributes]) {
        if (!a.value.includes("{{")) continue;
        const name = a.name;
        if (codeAttr.test(name)) {
          el.removeAttribute(name);
          continue;
        }
        const t = a.value;
        binds.push(() => {
          const v = fill(t, scopeOf(local));
          if (urlAttr.test(name) && !safeUrl(v)) el.removeAttribute(name);
          else el.setAttribute(name, v);
        });
      }
      wire(el, local);
    }
    for (const c of [...el.childNodes]) walk(c, local);
  };

  const each = (t, local) => {
    const path = t.getAttribute("data-ket-each");
    const as = t.getAttribute("data-ket-as") || "item";
    let nodes = [];
    let last;
    const inner = [];
    binds.push(() => {
      const list = get(scopeOf(local), path);
      if (list === last) return;
      last = list;
      for (const n of nodes) n.remove();
      nodes = [];
      inner.length = 0;
      const frag = document.createDocumentFragment();
      (Array.isArray(list) ? list : []).forEach((v, index) => {
        const c = t.content.cloneNode(true);
        const sub = { ...local, [as]: v, index };
        const start = binds.length;
        walk(c, sub);
        for (const b of binds.splice(start)) inner.push(b);
        nodes.push(...c.childNodes);
        frag.append(c);
      });
      t.after(frag);
    });
    binds.push(() => {
      for (const b of inner) b();
    });
  };

  const wire = (el, local) => {
    const iff = el.getAttribute("data-ket-if");
    if (iff) {
      const mark = document.createComment("ket-if");
      binds.push(() => {
        const on = test(iff, scopeOf(local));
        if (on && !el.isConnected && mark.parentNode) mark.replaceWith(el);
        else if (!on && el.parentNode) el.replaceWith(mark);
      });
    }
    const act = el.getAttribute("data-ket-action");
    if (act) {
      const form = el.tagName === "FORM";
      el.addEventListener(form ? "submit" : "click", (e) => {
        if (form) e.preventDefault();
        const fn = current.actions?.[act];
        if (typeof fn !== "function") return;
        const arg = form
          ? Object.fromEntries(new FormData(el))
          : el.hasAttribute("data-ket-arg")
            ? el.getAttribute("data-ket-arg")
            : undefined;
        fn(arg);
      });
    }
    const q = el.getAttribute("data-ket-input");
    if (q) {
      const read = () =>
        el.type === "checkbox"
          ? el.checked
          : el.type === "number" || el.type === "range"
            ? el.valueAsNumber
            : el.value;
      el.addEventListener(
        el.type === "checkbox" || el.type === "radio" ? "change" : "input",
        () => {
          const fn = current.actions?.answer;
          if (typeof fn === "function") fn(q, read());
        },
      );
      binds.push(() => {
        const v = current.answers?.[q];
        if (el.type === "checkbox") el.checked = !!v;
        else if (el.type === "radio") el.checked = v != null && String(v) === el.value;
        else if (v != null && document.activeElement !== el && el.value !== String(v))
          el.value = String(v);
      });
    }
    const kq = el.getAttribute("data-ket-kit");
    if (kq) {
      let input;
      binds.push(() => {
        const qs = current.survey?.questions || [];
        // "current": the question of the step on screen
        const q = kq === "current" ? qs[current.step || 0] : qs.find((x) => x.id === kq);
        if (!q) return;
        const args = { ...current, question: q };
        if (input) input.update(args);
        else input = kitMount(el, args);
      });
    }
    const mo = el.getAttribute("data-ket-motion");
    if (mo) {
      const enter = /(?:^|\s)enter:([\w-]+)/.exec(mo);
      if (enter) queueMicrotask(() => animate(el, enter[1], false, current.env?.reducedMotion));
    }
  };

  const frag = tpl.content.cloneNode(true);
  walk(frag, null);
  root.append(frag);
  const run = () => {
    for (const b of binds.slice()) b();
  };
  run();
  return (p) => {
    current = p;
    run();
  };
}

// --- mount (19 §7.3) ------------------------------------------------------------------------------------------
const TOKENS = [
  "surface",
  "fg",
  "muted",
  "accent",
  "accentFg",
  "border",
  "line",
  "error",
  "backdrop",
];
const kebab = (k) => k.replace(/[A-Z]/g, (c) => `-${c.toLowerCase()}`);
// values reach a stylesheet: nothing that could close the rule, open a comment or load a URL
const safe = (v) => String(v).replace(/[;{}<>\\@]|\/\*|\*\/|url\(/gi, "");

/** The `--ket-*` rule text of a look (`{light, dark, scheme, radius, font}`) on selector `sel`. */
export function lookCss(look, sel) {
  if (!look) return "";
  const vars = (t) =>
    TOKENS.filter((k) => t && t[k] != null)
      .map((k) => `--ket-${kebab(k)}:${safe(t[k])}`)
      .join(";");
  const rest = [
    look.radius != null && `--ket-radius:${Number(look.radius) || 0}px`,
    look.font && `--ket-font:${safe(look.font)}`,
  ]
    .filter(Boolean)
    .join(";");
  const light = `${sel}{${vars(look.light)};color-scheme:light${rest ? `;${rest}` : ""}}`;
  if (look.scheme === "dark")
    return `${sel}{${vars(look.dark)};color-scheme:dark${rest ? `;${rest}` : ""}}`;
  if (look.scheme === "auto")
    return `${light}@media (prefers-color-scheme:dark){${sel}{${vars(look.dark)};color-scheme:dark}}`;
  return light;
}

const sheet = (text) => {
  if (typeof CSSStyleSheet === "function" && "replaceSync" in CSSStyleSheet.prototype) {
    const s = new CSSStyleSheet();
    s.replaceSync(text);
    return s;
  }
  return text;
};

const adopt = (root, items) => {
  const sheets = items.filter((s) => typeof s !== "string");
  if (sheets.length) root.adoptedStyleSheets = [...(root.adoptedStyleSheets || []), ...sheets];
  for (const s of items.filter((x) => typeof x === "string")) {
    const st = document.createElement("style");
    st.textContent = s;
    (root.head || root).append(st);
  }
};

const FOCUSABLE =
  'a[href],button:not([disabled]),input:not([disabled]):not([type="hidden"]),select:not([disabled]),textarea:not([disabled]),[tabindex]:not([tabindex="-1"])';

function trap(root, scope, onEscape) {
  const list = () => [...scope.querySelectorAll(FOCUSABLE)].filter((e) => !e.closest("[hidden]"));
  const active = () =>
    root.activeElement !== undefined ? root.activeElement : document.activeElement;
  const onKey = (e) => {
    if (e.key === "Escape") {
      e.stopPropagation();
      onEscape();
      return;
    }
    if (e.key !== "Tab") return;
    const f = list();
    if (!f.length) return e.preventDefault();
    const i = f.indexOf(active());
    const next = e.shiftKey ? (i <= 0 ? f.length - 1 : i - 1) : i === f.length - 1 ? 0 : i + 1;
    e.preventDefault();
    f[next].focus();
  };
  scope.addEventListener("keydown", onKey);
  const before = document.activeElement;
  requestAnimationFrame(() => list()[0]?.focus());
  return () => {
    scope.removeEventListener("keydown", onKey);
    if (before && typeof before.focus === "function" && before.isConnected) before.focus();
  };
}

/**
 * Mounts item module default `ui` (a component of this family, or an `htmlUi`) and returns `{update, unmount}`.
 * `o`: `target` (default document.body), `sandbox` (`shadow` default; `none` in the iframe host page), `css`
 * (the item's CSS text), `look` (`{light, dark, scheme, radius, font}` tokens), `strings`, `env` (`locale`, `dir`,
 * `scheme`, `reducedMotion`, `device`, `platform`), `props` (the kind's props), `actions`, `track(name, props)`,
 * `modal` (focus trap, Escape dismisses), `motion` (`{enter, exit}` presets), `id`.
 */
export function mountUi(ui, o) {
  const env = o.env || {};
  const target = o.target || document.body;
  const shadow = o.sandbox !== "none";
  const host = shadow ? document.createElement("ket-ui") : target;
  const root = shadow ? host.attachShadow({ mode: "open" }) : document;
  if (shadow) {
    if (o.id) host.setAttribute("data-ket-ui", o.id);
    if (env.reducedMotion) host.setAttribute("data-reduced-motion", "");
  }
  const sel = shadow ? ":host" : ":root";
  adopt(root, [
    sheet(lookCss(o.look, sel) + (shadow ? ":host{all:initial;display:contents}" : "")),
    ...(o.css ? [sheet(o.css)] : []),
  ]);
  const box = document.createElement("div");
  box.setAttribute("dir", env.dir || "ltr");
  if (env.locale) box.setAttribute("lang", env.locale);
  box.setAttribute("data-ket-root", "");
  (shadow ? root : target).append(box);
  if (shadow) target.append(host);

  const dark =
    o.look && (o.look.scheme === "dark" || (o.look.scheme === "auto" && env.scheme === "dark"));
  const tokens = o.look
    ? {
        scheme: dark ? "dark" : "light",
        ...(dark ? o.look.dark : o.look.light),
        radius: o.look.radius,
        font: o.look.font,
      }
    : {};
  const track = o.track || (() => {});
  const props = (p) => {
    const all = {
      ...p,
      look: tokens,
      strings: o.strings || {},
      env,
      ket: { track },
      actions: o.actions || {},
    };
    setSurvey(all);
    return all;
  };

  let render;
  let cleanups = [];
  if (ui && ui.kind === "html") {
    const p = props(o.props);
    render = bindHtml(box, ui.html, p);
    for (const b of ui.behaviours || []) {
      const r = typeof b.default === "function" ? b.default({ ...p, root: box }) : undefined;
      if (typeof r === "function") cleanups.push(r);
    }
  } else {
    const h = mountComponent(ui, box, props(o.props));
    render = (p) => h.update(p);
    cleanups.push(() => h.unmount());
  }
  const motion = o.motion || {};
  animate(box, motion.enter, false, env.reducedMotion);
  if (o.modal) {
    const a = o.actions || {};
    cleanups.push(trap(root, box, () => (a.dismiss || a.close || (() => {}))()));
  }

  let gone = false;
  return {
    root: box,
    update(p) {
      if (!gone) render(props(p));
    },
    async unmount() {
      if (gone) return;
      gone = true;
      await animate(box, motion.exit || motion.enter, true, env.reducedMotion);
      for (const c of cleanups) c();
      cleanups = [];
      if (shadow) host.remove();
      else box.remove();
    },
  };
}
