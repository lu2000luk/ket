// The only script a page runs before the reader acts (30 §16): the table of contents' highlight, the later sections of
// a large reference page, and the React app on demand. The page is complete HTML; root.tsx leaves the app's entry inert (`#app-entry`), and the first hover, focus,
// press or shortcut on a control starts it. A click or shortcut that arrives before the app is live is held and
// replayed. Plain JavaScript: Vite serves this file as it is (`?url`).
(() => {
  const BASE = document.currentScript.dataset.base;
  const LINK_WAIT_MS = 1000;
  const CONTROL = "a[href], button, [data-feature=versions] > summary";
  const held = [];
  let started = false;
  let live = false;

  function start() {
    if (started) return;
    started = true;
    const entry = document.getElementById("app-entry");
    if (!entry) return;
    for (const href of entry.dataset.preload.split(" ")) {
      const link = document.createElement("link");
      link.rel = "modulepreload";
      link.href = href;
      document.head.append(link);
    }
    const script = document.createElement("script");
    script.type = "module";
    script.textContent = entry.textContent;
    document.head.append(script);
  }

  const warm = (e) => {
    if (!live && e.target.closest?.(CONTROL)) start();
  };
  for (const type of ["pointerover", "pointerdown", "focusin"]) addEventListener(type, warm, true);

  // links the app would open in place; the browser follows every other link itself
  const inApp = (a) => {
    if (a.target || a.hasAttribute("download") || a.origin !== location.origin) return false;
    if (!`${a.pathname}/`.startsWith(BASE) || a.pathname.startsWith(`${BASE}_files/`)) return false;
    return !a.pathname.endsWith(".md") && !(a.hash && a.pathname === location.pathname);
  };

  addEventListener(
    "click",
    (e) => {
      if (live || e.button || e.metaKey || e.ctrlKey || e.shiftKey || e.altKey) return;
      const el = e.target.closest?.("a[href], button[type=button]");
      if (!el || (el.localName === "a" && !inApp(el))) return;
      e.preventDefault();
      e.stopPropagation();
      start();
      let done = false;
      held.push(() => {
        if (!done) el.click();
      });
      // a slow or failed load never blocks a link: it opens as a normal page
      if (el.localName === "a")
        setTimeout(() => {
          if (live) return;
          done = true;
          location.assign(el.href);
        }, LINK_WAIT_MS);
    },
    true,
  );

  // the shortcuts of shell.tsx, page-actions.tsx and search-trigger.tsx
  addEventListener(
    "keydown",
    (e) => {
      if (live || e.altKey) return;
      const search = (e.metaKey || e.ctrlKey) && !e.shiftKey && e.key.toLowerCase() === "k";
      const plain = !e.metaKey && !e.ctrlKey && ["/", "[", "]", "t", "c"].includes(e.key);
      if (!search && !plain) return;
      if (plain && e.target.closest?.("input, textarea, select, [contenteditable=true]")) return;
      e.preventDefault();
      start();
      const { target, key, code, metaKey, ctrlKey, shiftKey } = e;
      const init = { key, code, metaKey, ctrlKey, shiftKey, bubbles: true, cancelable: true };
      held.push(() => target.dispatchEvent(new KeyboardEvent("keydown", init)));
    },
    true,
  );

  addEventListener("ket:live", () => {
    live = true;
    for (const replay of held.splice(0)) replay();
  });

  // the heading being read, marked in "On this page"; the app asks again after it opens another page
  let io;
  function spy() {
    io?.disconnect();
    const links = new Map();
    for (const a of document.querySelectorAll('nav[aria-label="On this page"] a')) {
      a.removeAttribute("aria-current");
      const head = document.getElementById(a.getAttribute("href").slice(1));
      if (head) links.set(head, a);
    }
    const seen = new Set();
    io = new IntersectionObserver(
      (entries) => {
        for (const e of entries) seen[e.isIntersecting ? "add" : "delete"](e.target);
        const first = [...links.keys()].find((h) => seen.has(h));
        if (!first) return;
        for (const [h, a] of links)
          if (h === first) a.setAttribute("aria-current", "location");
          else a.removeAttribute("aria-current");
      },
      { rootMargin: "-64px 0px -60% 0px" },
    );
    for (const h of links.keys()) io.observe(h);
  }
  addEventListener("ket:toc", spy);
  spy();

  // the bodies a large page left out of its document (content/sections.ts), put in with what is on screen kept still
  const gaps = [...document.querySelectorAll("[data-later]")];
  const target = () => document.getElementById(location.hash.slice(1));
  function fill(bodies) {
    const wanted = target();
    const heads = [...document.querySelectorAll(".prose :is(h2, h3)")];
    const anchor = wanted ?? heads.find((h) => h.getBoundingClientRect().bottom > 0);
    const root = document.documentElement;
    root.style.overflowAnchor = "none";
    const top = anchor?.getBoundingClientRect().top;
    gaps.forEach((gap, i) => {
      gap.outerHTML = bodies[i];
    });
    if (anchor) scrollBy({ top: anchor.getBoundingClientRect().top - top, behavior: "instant" });
    // a link to a field inside one of them
    if (!wanted) target()?.scrollIntoView();
    requestAnimationFrame(() => {
      root.style.overflowAnchor = "";
    });
  }
  if (gaps.length)
    fetch(gaps[0].dataset.src)
      .then((r) => (r.ok ? r.json() : Promise.reject(r.status)))
      .then(fill)
      // the headings and a link to the markdown stay
      .catch(() => {
        for (const gap of gaps) gap.removeAttribute("data-later");
      });

  // on wide screens a reference page's try-it panel starts open (components/article.tsx)
  if (
    document.documentElement.dataset.fTryIt !== "off" &&
    matchMedia("(min-width: 1280px)").matches &&
    document.querySelector(".ref-aside [data-tryit]")
  )
    start();
})();
