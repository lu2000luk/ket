// The UI Kit preview host page (roadmap #380), loaded by the dashboard as /ui-preview.html in a sandbox="allow-scripts"
// iframe (an opaque origin: the item code never reaches the dashboard). It is a static file so it gets its own CSP
// (the dashboard CSP blocks the data: module imports a preview needs). The parent posts `mount` with the item entry
// as a data URL, its CSS, look, strings, env and props; the page draws the host backdrop, mounts the item through its
// kit runtime (`__ket_mount`, Shadow DOM like on the customer site), plays survey steps locally, reports every action,
// runs the accessibility checks (Ket's own plus axe-core) on request, overlays the focus order and takes screenshots for the agent (#379).

const post = (m) => parent.postMessage(Object.assign({ ketUiPreview: 1 }, m), "*");
const stage = document.getElementById("stage");
const bd = document.getElementById("bd");
const ov = document.getElementById("ov");
let handle = null;
let cur = null;
let props = null;
let seq = 0;

const safe = (v) => {
  try {
    return JSON.parse(JSON.stringify(v, (_k, x) => (x instanceof Blob ? "[Blob]" : x)));
  } catch {
    return String(v);
  }
};
const rate = (r) => {
  for (const a of document.getAnimations()) a.playbackRate = r;
};

function local(name, args) {
  if (cur.kind !== "survey" || !handle) return undefined;
  const n = props.survey?.questions?.length ?? 0;
  if (name === "answer")
    props = Object.assign({}, props, {
      answers: Object.assign({}, props.answers, { [args[0]]: args[1] }),
    });
  else if (name === "next")
    props = Object.assign({}, props, { step: Math.min(n - 1, (props.step ?? 0) + 1) });
  else if (name === "back")
    props = Object.assign({}, props, { step: Math.max(0, (props.step ?? 0) - 1) });
  else return undefined;
  handle.update(props);
  return undefined;
}

async function mount(d) {
  const my = ++seq;
  if (handle) {
    const h = handle;
    handle = null;
    try {
      await h.unmount();
    } catch {}
  }
  if (my !== seq) return;
  stage.replaceChildren();
  ov.replaceChildren();
  cur = d;
  props = d.props;
  document.documentElement.style.colorScheme = d.env.scheme;
  bd.className = `bd ${d.backdrop} ${d.env.scheme}`;
  bd.style.backgroundImage = d.backdrop === "shot" && d.image ? `url(${d.image})` : "";
  try {
    const m = await import(d.url);
    if (my !== seq) return;
    if (typeof m.__ket_mount !== "function") throw new Error("nomount");
    const actions = {};
    for (const n of d.actions)
      actions[n] = (...args) => {
        post({ t: "action", name: n, args: safe(args) });
        if (n === "captureScreenshot") return Promise.resolve(new Blob([], { type: "image/png" }));
        local(n, args);
        return n === "submit" || n === "grantAll" || n === "denyAll" || n === "save"
          ? Promise.resolve()
          : undefined;
      };
    handle = m.__ket_mount(m.default, {
      sandbox: "shadow",
      target: stage,
      css: d.css,
      look: d.look,
      strings: d.strings,
      env: d.env,
      props,
      actions,
      track: (name, p) => post({ t: "action", name: "track", args: safe([name, p]) }),
      modal: d.modal,
      motion: d.motion,
      id: "preview",
    });
    if (d.rate !== 1) rate(d.rate);
    if (d.order) requestAnimationFrame(() => order(true));
    post({ t: "mounted" });
  } catch (e) {
    post({ t: "failed", message: String(e?.message || e) });
  }
}

const root = () => stage.querySelector("ket-ui")?.shadowRoot ?? stage;
const TABBABLE =
  "button:not([disabled]),a[href],input:not([disabled]),select:not([disabled]),textarea:not([disabled]),[tabindex]:not([tabindex='-1'])";
const visible = (el) => {
  const r = el.getBoundingClientRect();
  const cs = getComputedStyle(el);
  return r.width > 0 && r.height > 0 && cs.visibility !== "hidden";
};

function order(on) {
  ov.replaceChildren();
  if (!on) return;
  [...root().querySelectorAll(TABBABLE)].filter(visible).forEach((el, i) => {
    const r = el.getBoundingClientRect();
    const b = document.createElement("span");
    b.className = "badge";
    b.textContent = String(i + 1);
    b.style.left = `${Math.max(0, r.left - 8)}px`;
    b.style.top = `${Math.max(0, r.top - 8)}px`;
    ov.append(b);
    const o = document.createElement("span");
    o.className = "ring";
    Object.assign(o.style, {
      left: `${r.left}px`,
      top: `${r.top}px`,
      width: `${r.width}px`,
      height: `${r.height}px`,
    });
    ov.append(o);
  });
}

// --- accessibility checks (19 §13.4) -------------------------------------------------------------------------
function rgb(s) {
  let m = /^rgba?\(([^)]+)\)$/.exec(s);
  if (m) {
    const p = m[1]
      .split(/[\s,/]+/)
      .filter(Boolean)
      .map(Number);
    return [p[0], p[1], p[2], p.length > 3 ? p[3] : 1];
  }
  m = /^color\(srgb ([^)]+)\)$/.exec(s);
  if (m) {
    const p = m[1]
      .split(/[\s/]+/)
      .filter(Boolean)
      .map(Number);
    return [p[0] * 255, p[1] * 255, p[2] * 255, p.length > 3 ? p[3] : 1];
  }
  return null;
}
const lum = ([r, g, b]) => {
  const f = (c) => {
    c /= 255;
    return c <= 0.03928 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4;
  };
  return 0.2126 * f(r) + 0.7152 * f(g) + 0.0722 * f(b);
};
const ratio = (a, b) => {
  const x = lum(a),
    y = lum(b);
  return (Math.max(x, y) + 0.05) / (Math.min(x, y) + 0.05);
};
const over = (f, b) => [0, 1, 2].map((i) => f[i] * f[3] + b[i] * (1 - f[3])).concat(1);
function bgOf(el) {
  for (let e = el; e; e = e.parentElement || e.getRootNode()?.host || null) {
    const c = rgb(getComputedStyle(e).backgroundColor);
    if (c && c[3] >= 0.5) return c;
    if (e === document.body) break;
  }
  return cur.env.scheme === "dark" ? [15, 17, 21, 1] : [255, 255, 255, 1];
}
function nameOf(el) {
  const r = el.getRootNode();
  const by = el.getAttribute("aria-labelledby");
  if (by)
    return by
      .split(/\s+/)
      .map((id) => (r.getElementById ? r.getElementById(id) : null)?.textContent || "")
      .join(" ")
      .trim();
  const l = el.getAttribute("aria-label") || el.getAttribute("title");
  if (l) return l.trim();
  if (el.matches("input,textarea,select")) {
    const lab = el.closest("label") || (el.id && r.querySelector?.(`label[for='${el.id}']`));
    return lab ? lab.textContent.trim() : "";
  }
  return (el.textContent || "").trim() || el.querySelector("img[alt]")?.alt || "";
}
const text = (el) => (el.textContent || "").trim().slice(0, 60) || el.tagName.toLowerCase();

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
        if (v < min)
          out.push({
            rule: "contrast",
            severity: "error",
            text: text(el),
            value: `${v.toFixed(2)}:1`,
            min: `${min}:1`,
          });
      }
    }
    if (el.matches(TABBABLE)) {
      const b = el.getBoundingClientRect();
      if (b.width < 24 || b.height < 24)
        out.push({
          rule: "target",
          severity: "warning",
          text: text(el),
          value: `${Math.round(b.width)}×${Math.round(b.height)}`,
        });
      if (!nameOf(el))
        out.push({ rule: "name", severity: "error", text: el.tagName.toLowerCase() });
    }
    if (el.matches("img") && !el.hasAttribute("alt"))
      out.push({ rule: "alt", severity: "error", text: el.getAttribute("src") || "img" });
    if (
      el.matches("[role=dialog],[role=alertdialog],dialog") &&
      !el.getAttribute("aria-label") &&
      !el.getAttribute("aria-labelledby")
    )
      out.push({ rule: "dialog", severity: "error", text: text(el) });
  }
  if (
    cur.env.reducedMotion &&
    document
      .getAnimations()
      .some((a) => a.playState === "running" && a.effect && a.effect.getTiming().duration > 0)
  )
    out.push({ rule: "motion", severity: "warning", text: "" });
  if (cur.modal && !r.querySelector("[role=dialog],[role=alertdialog],dialog"))
    out.push({ rule: "modal", severity: "warning", text: "" });
  return out;
}

// --- libraries the parent posts (19 §12, §13.4): axe-core 4.14.1 and modern-screenshot 4.7.0 -----------------
// This page is an opaque origin, so the dashboard posts their source once per load; each runs from a blob: URL.
let axeLib = null;
let shotLib = null;
function load(libs) {
  if (!libs) return;
  const url = (code) => URL.createObjectURL(new Blob([code], { type: "text/javascript" }));
  if (!axeLib && libs.axe)
    axeLib = new Promise((resolve, reject) => {
      const s = document.createElement("script");
      s.src = url(libs.axe);
      s.onload = () =>
        window.axe ? resolve(window.axe) : reject(new Error("axe-core did not load"));
      s.onerror = () => reject(new Error("axe-core did not load"));
      document.head.append(s);
    });
  if (!shotLib && libs.shot) shotLib = import(url(libs.shot));
}

// axe-core over the stage (the item's open shadow root included); color contrast and target size stay Ket's
// checks (they read the item's real background and the device frame), the rest are axe rules
// (and page-level rules: an item is a fragment of the customer's page, not a page)
const AXE_SKIP = Object.fromEntries(
  [
    "color-contrast",
    "target-size",
    "region",
    "landmark-one-main",
    "page-has-heading-one",
    "bypass",
    "document-title",
    "html-has-lang",
  ].map((r) => [r, { enabled: false }]),
);
async function axeChecks() {
  if (!axeLib) return [];
  try {
    const axe = await axeLib;
    const r = await axe.run(stage, { resultTypes: ["violations"], rules: AXE_SKIP });
    return r.violations.flatMap((v) =>
      v.nodes.slice(0, 5).map((n) => ({
        rule: "axe",
        severity: v.impact === "critical" || v.impact === "serious" ? "error" : "warning",
        text: `${v.help}: ${[].concat(...n.target).join(" ")}`.slice(0, 200),
        value: v.id,
      })),
    );
  } catch {
    return [];
  }
}

// --- screenshot (19 §12 ui_preview_snapshot) ---------------------------------------------------------------
// The page as the member sees it (backdrop and item, shadow tree included) through modern-screenshot; without it
// (not posted, or it failed) each element is cloned with its computed style into an SVG foreignObject on a canvas.
const XHTML = "http://www.w3.org/1999/xhtml";
function styled(src) {
  if (src.nodeType === 3) return document.createTextNode(src.textContent);
  if (src.nodeType !== 1 || src.id === "ov" || /^(SCRIPT|STYLE|LINK|TEMPLATE)$/.test(src.tagName))
    return null;
  if (src instanceof SVGElement) {
    const svg = src.cloneNode(true);
    const cs = getComputedStyle(src);
    svg.setAttribute(
      "style",
      `color:${cs.color};width:${cs.width};height:${cs.height};display:${cs.display}`,
    );
    return svg;
  }
  const tag = src.tagName.includes("-") ? "div" : src.tagName.toLowerCase();
  const el = document.createElementNS(XHTML, tag);
  const cs = getComputedStyle(src);
  let css = "";
  for (let i = 0; i < cs.length; i++) css += `${cs[i]}:${cs.getPropertyValue(cs[i])};`;
  el.setAttribute("style", css);
  if (tag === "img" && /^data:/.test(src.currentSrc || src.src))
    el.setAttribute("src", src.currentSrc || src.src);
  if (tag === "input" || tag === "textarea") el.setAttribute("value", src.value);
  if (src.checked) el.setAttribute("checked", "");
  for (const c of src.shadowRoot ? src.shadowRoot.childNodes : src.childNodes) {
    const k = styled(c);
    if (k) el.append(k);
  }
  if (tag === "textarea") el.textContent = src.value;
  return el;
}
async function snap() {
  if (shotLib) {
    try {
      const { domToCanvas } = await shotLib;
      const c = await domToCanvas(document.body, {
        width: innerWidth,
        height: innerHeight,
        backgroundColor: cur?.env.scheme === "dark" ? "#0f1115" : "#ffffff",
        filter: (n) => !(n instanceof Element && n.id === "ov"),
      });
      const png = c.toDataURL("image/png");
      return png.length <= 1_900_000 ? png : c.toDataURL("image/jpeg", 0.8);
    } catch {
      // fall through to the built-in serializer
    }
  }
  return snapSvg();
}

async function snapSvg() {
  const w = innerWidth;
  const h = innerHeight;
  const root = styled(document.body);
  root.style.margin = "0";
  const xml = new XMLSerializer().serializeToString(root);
  const svg = `<svg xmlns="http://www.w3.org/2000/svg" width="${w}" height="${h}"><foreignObject x="0" y="0" width="100%" height="100%">${xml}</foreignObject></svg>`;
  const img = new Image();
  img.src = `data:image/svg+xml;charset=utf-8,${encodeURIComponent(svg)}`;
  await img.decode();
  const c = document.createElement("canvas");
  c.width = w;
  c.height = h;
  const g = c.getContext("2d");
  g.fillStyle = cur?.env.scheme === "dark" ? "#0f1115" : "#ffffff";
  g.fillRect(0, 0, w, h);
  g.drawImage(img, 0, 0);
  const png = c.toDataURL("image/png");
  // the agent's image limit is 2 MB: a busy page falls back to JPEG
  return png.length <= 1_900_000 ? png : c.toDataURL("image/jpeg", 0.8);
}

addEventListener("message", (e) => {
  const d = e.data;
  if (e.source !== parent || !d || d.ketUiHost !== 1) return;
  load(d.libs);
  if (d.t === "mount") mount(d);
  else if (d.t === "rate") rate(d.rate);
  else if (d.t === "order") order(d.on);
  else if (d.t === "check") {
    if (!handle) post({ t: "checks", id: d.id, results: [] });
    else {
      const own = checks();
      axeChecks().then((more) => post({ t: "checks", id: d.id, results: own.concat(more) }));
    }
  } else if (d.t === "snap")
    snap().then(
      (url) => post({ t: "snap", id: d.id, url }),
      (err) => post({ t: "snap", id: d.id, url: null, message: String(err?.message || err) }),
    );
});
post({ t: "ready" });
