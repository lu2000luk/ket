// Skeletons as tall as what they stand for (DESIGN.md "Loading and layout shift"). How many rows a table or how many
// lines a panel will have is unknown before the answer, so the page remembers: every `aria-busy` placeholder below
// <main> gets the height its content had on the last visit to this page, and nothing under it moves when the answer
// arrives. One observer in the shell covers every skeleton; a first visit has the skeleton's own size.
const KEY = "ket:heights";
const MAX = 500;
const BUSY = "[aria-busy=true]";

type Heights = Map<string, number>;

function read(): Heights {
  try {
    return new Map(JSON.parse(localStorage.getItem(KEY) ?? "[]") as [string, number][]);
  } catch {
    return new Map();
  }
}

/** This page's key and the one it shares with its siblings (another user's page, same tab). */
function pageKeys(): [string, string] {
  const { pathname, search } = location;
  const like = pathname.replace(/\/[^/]*[_\d][^/]*(?=\/|$)/g, "/*");
  const tab = new URLSearchParams(search).get("tab") ?? "";
  // a panel wraps differently on another width
  const w = Math.round(innerWidth / 100);
  return [`${pathname}${search}|${w}`, `${like}?${tab}|${w}`];
}

/** Where `el` sits below `root`, as child positions. */
function pathOf(root: Element, el: Element): string {
  const out: number[] = [];
  for (let e: Element | null = el; e && e !== root; e = e.parentElement)
    out.unshift(e.parentElement ? [...e.parentElement.children].indexOf(e) : 0);
  return out.join(".");
}

interface Held {
  page: string;
  keys: string[];
  parent: Element;
  prev: Element | null;
  next: Element | null;
}

/** Watches `root` until the returned function is called. */
export function holdHeights(root: HTMLElement): () => void {
  const heights = read();
  const waiting = new Map<HTMLElement, Held>();
  // answered, but the page still loads: their content may grow until it is done
  let answered: [HTMLElement, Held][] = [];

  const start = (el: HTMLElement) => {
    if (waiting.has(el) || !el.parentElement || el.parentElement.closest(BUSY)) return;
    const at = pathOf(root, el);
    const keys = pageKeys().map((k) => `${k}|${at}`);
    const h = keys.map((k) => heights.get(k)).find((x) => x !== undefined);
    if (h !== undefined) {
      el.style.height = `${h}px`;
      el.style.overflow = "clip";
    }
    waiting.set(el, {
      page: location.pathname,
      keys,
      parent: el.parentElement,
      prev: el.previousElementSibling,
      next: el.nextElementSibling,
    });
  };

  /** The height of what stands where the placeholder was: itself, or the siblings that replaced it. */
  const measure = (el: HTMLElement, h: Held): number => {
    if (el.isConnected) return el.offsetHeight;
    if (!h.parent.isConnected) return 0;
    const first = h.prev?.isConnected ? h.prev.nextElementSibling : h.parent.firstElementChild;
    const last = h.next?.isConnected ? h.next.previousElementSibling : h.parent.lastElementChild;
    if (!first || !last) return 0;
    return last.getBoundingClientRect().bottom - first.getBoundingClientRect().top;
  };

  const save = () => {
    let changed = false;
    for (const [el, h] of answered) {
      const px = h.page === location.pathname ? Math.round(measure(el, h)) : 0;
      if (px <= 0) continue;
      for (const k of h.keys) {
        if (heights.get(k) !== px) changed = true;
        // the newest last: the oldest pages are the ones forgotten
        heights.delete(k);
        heights.set(k, px);
      }
    }
    answered = [];
    if (!changed) return;
    for (const k of [...heights.keys()].slice(0, Math.max(0, heights.size - MAX)))
      heights.delete(k);
    try {
      localStorage.setItem(KEY, JSON.stringify([...heights]));
    } catch {
      // full or blocked: the next visit starts from the skeleton's own size
    }
  };

  const onChange = (records: MutationRecord[]) => {
    for (const r of records)
      for (const n of r.addedNodes)
        if (n instanceof HTMLElement && n.isConnected) {
          if (n.matches(BUSY)) start(n);
          for (const el of n.querySelectorAll<HTMLElement>(BUSY)) start(el);
        }
    for (const [el, h] of waiting) {
      if (el.isConnected && el.getAttribute("aria-busy") === "true") continue;
      waiting.delete(el);
      el.style.height = "";
      el.style.overflow = "";
      answered.push([el, h]);
    }
    if (waiting.size === 0 && answered.length > 0) save();
  };

  for (const el of root.querySelectorAll<HTMLElement>(BUSY)) start(el);
  const observer = new MutationObserver(onChange);
  observer.observe(root, {
    childList: true,
    subtree: true,
    attributes: true,
    attributeFilter: ["aria-busy"],
  });
  return () => observer.disconnect();
}
