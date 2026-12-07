// The UI Kit preview's host page (19 §13.3), loaded as `srcdoc` into a `sandbox="allow-scripts"` iframe (an opaque
// origin: the item's code never reaches the dashboard). The parent posts `mount` with the item's entry as a data
// URL (`linkModules`), its CSS, look, strings, env and props; the page draws the host backdrop, mounts the item
// through its own kit runtime (`__ket_mount`, Shadow DOM like on the customer's site), plays survey steps locally,
// reports every action, runs the accessibility checks on request and overlays the focus order.
const SCRIPT = String.raw`
const post = (m) => parent.postMessage(Object.assign({ ketUiPreview: 1 }, m), "*");
const stage = document.getElementById("stage");
const bd = document.getElementById("bd");
const ov = document.getElementById("ov");
let handle = null;
let cur = null;
let props = null;
let seq = 0;

const safe = (v) => { try { return JSON.parse(JSON.stringify(v, (k, x) => (x instanceof Blob ? "[Blob]" : x))); } catch { return String(v); } };
const rate = (r) => { for (const a of document.getAnimations()) a.playbackRate = r; };

function local(name, args) {
  if (cur.kind !== "survey" || !handle) return undefined;
  const n = props.survey?.questions?.length ?? 0;
  if (name === "answer") props = Object.assign({}, props, { answers: Object.assign({}, props.answers, { [args[0]]: args[1] }) });
  else if (name === "next") props = Object.assign({}, props, { step: Math.min(n - 1, (props.step ?? 0) + 1) });
  else if (name === "back") props = Object.assign({}, props, { step: Math.max(0, (props.step ?? 0) - 1) });
  else return undefined;
  handle.update(props);
  return undefined;
}

async function mount(d) {
  const my = ++seq;
  if (handle) { const h = handle; handle = null; try { await h.unmount(); } catch {} }
  if (my !== seq) return;
  stage.replaceChildren();
  ov.replaceChildren();
  cur = d;
  props = d.props;
  document.documentElement.style.colorScheme = d.env.scheme;
  bd.className = "bd " + d.backdrop + " " + d.env.scheme;
  bd.style.backgroundImage = d.backdrop === "shot" && d.image ? "url(" + d.image + ")" : "";
  try {
    const m = await import(d.url);
    if (my !== seq) return;
    if (typeof m.__ket_mount !== "function") throw new Error("nomount");
    const actions = {};
    for (const n of d.actions) actions[n] = (...args) => {
      post({ t: "action", name: n, args: safe(args) });
      if (n === "captureScreenshot") return Promise.resolve(new Blob([], { type: "image/png" }));
      local(n, args);
      return n === "submit" || n === "grantAll" || n === "denyAll" || n === "save" ? Promise.resolve() : undefined;
    };
    handle = m.__ket_mount(m.default, {
      sandbox: "shadow", target: stage, css: d.css, look: d.look, strings: d.strings, env: d.env, props,
      actions, track: (name, p) => post({ t: "action", name: "track", args: safe([name, p]) }),
      modal: d.modal, motion: d.motion, id: "preview",
    });
    if (d.rate !== 1) rate(d.rate);
    if (d.order) requestAnimationFrame(() => order(true));
    post({ t: "mounted" });
  } catch (e) {
    post({ t: "failed", message: String((e && e.message) || e) });
  }
}

const root = () => stage.querySelector("ket-ui")?.shadowRoot ?? stage;
const TABBABLE = "button:not([disabled]),a[href],input:not([disabled]),select:not([disabled]),textarea:not([disabled]),[tabindex]:not([tabindex='-1'])";
const visible = (el) => { const r = el.getBoundingClientRect(); const cs = getComputedStyle(el); return r.width > 0 && r.height > 0 && cs.visibility !== "hidden"; };

function order(on) {
  ov.replaceChildren();
  if (!on) return;
  [...root().querySelectorAll(TABBABLE)].filter(visible).forEach((el, i) => {
    const r = el.getBoundingClientRect();
    const b = document.createElement("span");
    b.className = "badge";
    b.textContent = String(i + 1);
    b.style.left = Math.max(0, r.left - 8) + "px";
    b.style.top = Math.max(0, r.top - 8) + "px";
    ov.append(b);
    const o = document.createElement("span");
    o.className = "ring";
    Object.assign(o.style, { left: r.left + "px", top: r.top + "px", width: r.width + "px", height: r.height + "px" });
    ov.append(o);
  });
}

// --- accessibility checks (19 §13.4) -------------------------------------------------------------------------
function rgb(s) {
  let m = /^rgba?\(([^)]+)\)$/.exec(s);
  if (m) {
    const p = m[1].split(/[\s,/]+/).filter(Boolean).map(Number);
    return [p[0], p[1], p[2], p.length > 3 ? p[3] : 1];
  }
  m = /^color\(srgb ([^)]+)\)$/.exec(s);
  if (m) {
    const p = m[1].split(/[\s/]+/).filter(Boolean).map(Number);
    return [p[0] * 255, p[1] * 255, p[2] * 255, p.length > 3 ? p[3] : 1];
  }
  return null;
}
const lum = ([r, g, b]) => { const f = (c) => { c /= 255; return c <= 0.03928 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4; }; return 0.2126 * f(r) + 0.7152 * f(g) + 0.0722 * f(b); };
const ratio = (a, b) => { const x = lum(a), y = lum(b); return (Math.max(x, y) + 0.05) / (Math.min(x, y) + 0.05); };
const over = (f, b) => [0, 1, 2].map((i) => f[i] * f[3] + b[i] * (1 - f[3])).concat(1);
function bgOf(el) {
  for (let e = el; e; e = e.parentElement || (e.getRootNode() && e.getRootNode().host) || null) {
    const c = rgb(getComputedStyle(e).backgroundColor);
    if (c && c[3] >= 0.5) return c;
    if (e === document.body) break;
  }
  return cur.env.scheme === "dark" ? [15, 17, 21, 1] : [255, 255, 255, 1];
}
function nameOf(el) {
  const r = el.getRootNode();
  const by = el.getAttribute("aria-labelledby");
  if (by) return by.split(/\s+/).map((id) => (r.getElementById ? r.getElementById(id) : null)?.textContent || "").join(" ").trim();
  const l = el.getAttribute("aria-label") || el.getAttribute("title");
  if (l) return l.trim();
  if (el.matches("input,textarea,select")) {
    const lab = el.closest("label") || (el.id && r.querySelector && r.querySelector("label[for='" + el.id + "']"));
    return lab ? lab.textContent.trim() : "";
  }
  return (el.textContent || "").trim() || (el.querySelector("img[alt]") || {}).alt || "";
}
const text = (el) => ((el.textContent || "").trim().slice(0, 60) || el.tagName.toLowerCase());

function checks() {
  const out = [];
  const r = root();
  for (const el of r.querySelectorAll("*")) {
    if (!visible(el)) continue;
    const cs = getComputedStyle(el);
    const own = [...el.childNodes].some((n) => n.nodeType === 3 && n.textContent.trim());
    if (own && +cs.opacity !== 0) {
      const fg = rgb(cs.color);
      const bg = bgOf(el);
      if (fg) {
        const v = ratio(over(fg, bg), bg);
        const size = parseFloat(cs.fontSize);
        const large = size >= 24 || (+cs.fontWeight >= 700 && size >= 18.66);
        const min = large ? 3 : 4.5;
        if (v < min) out.push({ rule: "contrast", severity: "error", text: text(el), value: v.toFixed(2) + ":1", min: min + ":1" });
      }
    }
    if (el.matches(TABBABLE)) {
      const b = el.getBoundingClientRect();
      if (b.width < 24 || b.height < 24) out.push({ rule: "target", severity: "warning", text: text(el), value: Math.round(b.width) + "×" + Math.round(b.height) });
      if (!nameOf(el)) out.push({ rule: "name", severity: "error", text: el.tagName.toLowerCase() });
    }
    if (el.matches("img") && !el.hasAttribute("alt")) out.push({ rule: "alt", severity: "error", text: el.getAttribute("src") || "img" });
    if (el.matches("[role=dialog],[role=alertdialog],dialog") && !el.getAttribute("aria-label") && !el.getAttribute("aria-labelledby"))
      out.push({ rule: "dialog", severity: "error", text: text(el) });
  }
  if (cur.env.reducedMotion && document.getAnimations().some((a) => a.playState === "running" && a.effect && a.effect.getTiming().duration > 0))
    out.push({ rule: "motion", severity: "warning", text: "" });
  if (cur.modal && !r.querySelector("[role=dialog],[role=alertdialog],dialog"))
    out.push({ rule: "modal", severity: "warning", text: "" });
  return out;
}

addEventListener("message", (e) => {
  const d = e.data;
  if (e.source !== parent || !d || d.ketUiHost !== 1) return;
  if (d.t === "mount") mount(d);
  else if (d.t === "rate") rate(d.rate);
  else if (d.t === "order") order(d.on);
  else if (d.t === "check") post({ t: "checks", id: d.id, results: handle ? checks() : [] });
});
post({ t: "ready" });
`;

const STYLE = `
html,body{margin:0;height:100%;overflow:hidden;font-family:system-ui,sans-serif}
.bd{position:fixed;inset:0;background-size:cover;background-position:top center}
.bd.light{background-color:#fff}.bd.dark{background-color:#0f1115}
.bd .app{display:none}
.bd.app .app{display:grid;grid-template-columns:200px 1fr;grid-template-rows:48px 1fr;height:100%}
.app>header{grid-column:1/3;border-bottom:1px solid var(--l)}
.app>nav{border-right:1px solid var(--l);padding:16px;display:grid;gap:10px;align-content:start}
.app>main{padding:24px;display:grid;gap:16px;align-content:start;grid-template-columns:repeat(auto-fill,minmax(180px,1fr))}
.app i{display:block;border-radius:6px;background:var(--i)}
.app nav i{height:10px}.app main i{height:120px;background:none;border:1px solid var(--l)}
.light{--l:#e5e7eb;--i:#eef0f3}.dark{--l:#262a33;--i:#1c2029}
@media (max-width:640px){.bd.app .app{grid-template-columns:1fr}.app>nav{display:none}}
#ov{position:fixed;inset:0;pointer-events:none;z-index:2147483647}
#ov .badge{position:absolute;min-width:16px;height:16px;padding:0 4px;border-radius:8px;background:#e11d48;color:#fff;font:600 11px/16px system-ui;text-align:center}
#ov .ring{position:absolute;outline:2px solid #e11d48;outline-offset:1px;border-radius:4px}
`;

const APP = `<div class="app"><header></header><nav><i></i><i></i><i></i><i></i></nav><main><i></i><i></i><i></i><i></i><i></i><i></i></main></div>`;

export const HOST_HTML = `<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><style>${STYLE}</style></head><body><div id="bd" class="bd blank light">${APP}</div><div id="stage"></div><div id="ov"></div><script type="module">${SCRIPT}</script></body></html>`;

export interface A11yResult {
  rule: "contrast" | "target" | "name" | "alt" | "dialog" | "motion" | "modal" | "compile";
  severity: "error" | "warning";
  text: string;
  value?: string;
  min?: string;
}
