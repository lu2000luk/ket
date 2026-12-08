// The iframe host page of custom UIs with `sandbox: "iframe"` (19 §7.3), served at /u/v1/<key>/frame.js inside a
// `sandbox="allow-scripts allow-forms"` iframe. The parent SDK posts {t: "ket-ui:init", ...} with the item's files
// and serializable props; this page preloads the static graph with SRI, imports the entry, mounts it into its own
// document with the kit runtime (sandbox "none") and turns every action into a message the parent answers.
let seq = 0;
let handle;
const waiting = new Map();
const post = (m) => parent.postMessage(m, "*");
addEventListener("message", async (e) => {
  const d = e.data;
  if (e.source !== parent || !d || typeof d.t !== "string") return;
  if (d.t === "ket-ui:result") {
    const w = waiting.get(d.id);
    waiting.delete(d.id);
    if (w) d.ok ? w[0](d.value) : w[1](new Error(String(d.error || "action failed")));
    return;
  }
  if (d.t === "ket-ui:update") return handle?.update(d.props);
  if (d.t !== "ket-ui:init" || handle) return;
  try {
    await Promise.all(
      (d.pre || []).map(
        ([href, integrity]) =>
          new Promise((ok, no) => {
            const l = document.createElement("link");
            l.rel = "modulepreload";
            l.href = d.base + href;
            if (integrity) l.integrity = integrity;
            l.crossOrigin = "anonymous";
            l.onload = ok;
            l.onerror = () => no(new Error("sri"));
            document.head.append(l);
          }),
      ),
    );
    const m = await import(d.base + d.js);
    const call =
      (name) =>
      (...args) =>
        new Promise((ok, no) => {
          const id = ++seq;
          waiting.set(id, [ok, no]);
          post({ t: "ket-ui:action", id, name, args });
        });
    const actions = Object.fromEntries((d.actions || []).map((n) => [n, call(n)]));
    handle = m.__ket_mount(m.default, {
      sandbox: "none",
      target: document.body,
      css: d.css,
      look: d.look,
      strings: d.strings,
      env: d.env,
      props: d.props,
      actions,
      track: (name, props) => post({ t: "ket-ui:track", name, props }),
      modal: d.modal,
      motion: d.motion,
      id: d.id,
    });
    watchBox();
    post({ t: "ket-ui:mounted" });
  } catch (err) {
    post({ t: "ket-ui:failed", reason: String(err?.message || err) });
  }
});
// the union box of the mounted elements: the parent lets pointer events through everywhere else (non-modal kinds)
let queued = false;
const sendBox = () => {
  queued = false;
  let [l, t, r, b] = [Infinity, Infinity, -Infinity, -Infinity];
  for (const el of document.body.querySelectorAll("*")) {
    const k = el.getBoundingClientRect();
    if (!k.width || !k.height) continue;
    [l, t, r, b] = [
      Math.min(l, k.left),
      Math.min(t, k.top),
      Math.max(r, k.right),
      Math.max(b, k.bottom),
    ];
  }
  post(
    r > l ? { t: "ket-ui:box", x: l, y: t, w: r - l, h: b - t } : { t: "ket-ui:box", w: 0, h: 0 },
  );
};
const queueBox = () => {
  if (queued) return;
  queued = true;
  requestAnimationFrame(sendBox);
};
const watchBox = () => {
  sendBox();
  new MutationObserver(queueBox).observe(document.body, {
    subtree: true,
    childList: true,
    attributes: true,
  });
  addEventListener("resize", queueBox);
  document.body.addEventListener("transitionend", queueBox, true);
  document.body.addEventListener("animationend", queueBox, true);
};
post({ t: "ket-ui:ready" });
