// The only script a page runs before the reader acts (30 §16): the table of contents' highlight, the later sections of
// a large reference page, the copy buttons of code blocks, and the React app on demand. The page is complete HTML;
// root.tsx leaves the app's entry inert (`#app-entry`), and the first hover, focus, press or shortcut on a control
// starts it. A click or shortcut that arrives before the app is live is held and replayed. When this file itself does
// not load, `_config.js` puts the page in its look without JavaScript. Plain JavaScript: Vite serves this
// file as it is (`?url`).
(() => {
  const BASE = document.currentScript.dataset.base;
  const LINK_WAIT_MS = 1000;
  const SECTIONS_WAIT_MS = 10_000;
  const NOTE_MS = 8000;
  const CONTROL = "a[href], button:not([data-copy]), [data-feature=versions] > summary";
  const held = [];
  let started = false;
  let live = false;
  let failed = false;

  // one message at the bottom of the window; with `reload` it stays and offers that
  let note;
  let noteTimer;
  function say(text, reload) {
    clearTimeout(noteTimer);
    note?.remove();
    note = document.createElement("div");
    note.className = "boot-note";
    note.setAttribute("role", "alert");
    note.append(text);
    if (reload) {
      // no `type`: the click handler below holds `button[type=button]`
      const again = document.createElement("button");
      again.textContent = "Reload";
      again.onclick = () => location.reload();
      note.append(again);
    } else noteTimer = setTimeout(() => note.remove(), NOTE_MS);
    document.body.append(note);
  }
  const sayFailed = () =>
    say("The page's controls did not load. Check your connection, then reload the page.", true);

  // offline, or a page from before a deploy whose files are gone: links open as normal pages, the rest says why
  function fail() {
    if (live) return;
    failed = true;
    for (const h of held.splice(0)) h.fail();
  }

  function start() {
    if (started) return;
    started = true;
    const entry = document.getElementById("app-entry");
    if (!entry) return;
    for (const href of entry.dataset.preload.split(" ")) {
      const link = document.createElement("link");
      link.rel = "modulepreload";
      link.href = href;
      link.onerror = fail;
      document.head.append(link);
    }
    const script = document.createElement("script");
    script.type = "module";
    script.onerror = fail;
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

  // Copying happens here, in the reader's gesture: Safari refuses the clipboard to a click replayed later.
  async function copyCode(button) {
    const pre = button
      .closest("figure")
      ?.querySelector('[role="tabpanel"]:not([hidden]) pre, :scope > pre');
    if (!pre) return;
    try {
      await navigator.clipboard.writeText(pre.textContent.replace(/\n$/, ""));
    } catch {
      getSelection().selectAllChildren(pre);
      const why = isSecureContext ? "" : " because this site is not served over HTTPS";
      const how = matchMedia("(pointer: coarse)").matches
        ? "from the selection's menu"
        : `with ${document.documentElement.classList.contains("mac") ? "⌘C" : "Ctrl+C"}`;
      say(`The browser blocked copying${why}. The code is selected: copy it ${how}.`);
      return;
    }
    button.dataset.copied = "";
    button.setAttribute("aria-label", "Copied");
    setTimeout(() => {
      delete button.dataset.copied;
      button.setAttribute("aria-label", "Copy code");
    }, 1500);
  }

  // "Copy page" before the app: the write starts now and the replayed click takes its outcome (page-actions.tsx)
  function copyPage() {
    const button = document.querySelector("button[data-copy-page]");
    if (!button?.offsetParent || window.ketCopy) return;
    if (!navigator.clipboard?.write || typeof ClipboardItem === "undefined") return;
    const text = fetch(button.dataset.copyPage)
      .then((r) => (r.ok ? r.text() : Promise.reject(new Error(`HTTP ${r.status}`))))
      .then((t) => new Blob([t], { type: "text/plain" }));
    window.ketCopy = navigator.clipboard.write([new ClipboardItem({ "text/plain": text })]);
    window.ketCopy.catch(() => {});
  }

  addEventListener(
    "click",
    (e) => {
      const code = e.target.closest?.("button[data-copy]");
      if (code) return void copyCode(code);
      if (live || e.button || e.metaKey || e.ctrlKey || e.shiftKey || e.altKey) return;
      const el = e.target.closest?.("a[href], button[type=button]");
      const isLink = el?.localName === "a";
      if (!el || (isLink && (failed || !inApp(el)))) return;
      e.preventDefault();
      e.stopPropagation();
      if (failed) return sayFailed();
      if (el.matches("[data-copy-page]")) copyPage();
      let done = false;
      const open = () => {
        if (live || done) return;
        done = true;
        location.assign(el.href);
      };
      held.push({
        run: () => {
          if (!done) el.click();
        },
        fail: isLink ? open : sayFailed,
      });
      start();
      // a slow load never blocks a link: it opens as a normal page
      if (isLink) setTimeout(open, LINK_WAIT_MS);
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
      if (failed) return sayFailed();
      if (e.key === "c" && !getSelection().toString()) copyPage();
      const { target, key, code, metaKey, ctrlKey, shiftKey } = e;
      const init = { key, code, metaKey, ctrlKey, shiftKey, bubbles: true, cancelable: true };
      held.push({
        run: () => target.dispatchEvent(new KeyboardEvent("keydown", init)),
        fail: sayFailed,
      });
      start();
    },
    true,
  );

  addEventListener("ket:live", () => {
    live = true;
    if (failed) note?.remove();
    for (const h of held.splice(0)) h.run();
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
    fetch(gaps[0].dataset.src, { signal: AbortSignal.timeout(SECTIONS_WAIT_MS) })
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
