// Skeletons as tall as what they stand for (DESIGN.md "Loading and layout shift"). How many rows a table or how many
// lines a panel will have is unknown before the answer, so the page remembers: every placeholder below <main>
// (`aria-busy`, or a `Skeleton`) gets the height its content had on the last visit to this page, and nothing under it moves when the answer
// arrives. One observer in the shell covers every skeleton; a first visit has the skeleton's own size, marked `data-unmeasured`
// so that a stack of sections shows in order (styles.css `.shows-in-order`).
const KEY = "ket:heights";
const MAX = 500;
/** charts and nested parts get their size a moment after the answer */
const SETTLE_MS = 300;
/** what stands for content: a region that says it loads, or a bare `Skeleton` */
const BUSY = "[aria-busy=true],[data-slot=skeleton]";

type Heights = Map<string, number>;

/** Forgets every page (a sign-out: the next person on this browser starts anew). */
export function forgetHeights() {
  try {
    localStorage.removeItem(KEY);
  } catch {
    // storage blocked: nothing was kept
  }
}

/** Paths and searches hold ids and emails: what stays in the browser is a 64-bit FNV-1a hash of them. */
function hashed(s: string): string {
  let h = 0xcbf29ce484222325n;
  for (let i = 0; i < s.length; i++)
    h = BigInt.asUintN(64, (h ^ BigInt(s.charCodeAt(i))) * 0x100000001b3n);
  return h.toString(36);
}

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
  return [hashed(`${pathname}${search}|${w}`), hashed(`${like}?${tab}|${w}`)];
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
  el: Element;
  /** the placeholder, or the outermost box that holds nothing else: what its answer resizes */
  host: Element;
  /** what `host` is taller than the placeholder (its padding) */
  extra: number;
  /** the inline styles they came with (height and overflow of the placeholder, display of `host`), given back after */
  own: [height: string, overflow: string, display: string];
  parent: Element;
  prev: Element | null;
  /** where it starts in `parent` */
  offset: number;
  /** the placeholders right after it, then what follows them */
  run: Element[];
  /** the first placeholder of the run it is in, when that is another one */
  lead?: Held;
  /** the last of a group whose height is only known together: that height, of which it takes what is left */
  group?: number;
  /** its height when it answered before the placeholders after it, which hide it from a later measure */
  early?: number;
  after: Element | null;
}

const heightOf = (el: Element) => el.getBoundingClientRect().height;
const topOf = (el: Element) => el.getBoundingClientRect().top;
const bottomOf = (el: Element) => el.getBoundingClientRect().bottom;

/** What the ones before it leave of its group's height. */
const rest = ({ group = 0, lead, host, extra }: Held) => {
  if (!lead) return 0;
  const top = lead.host.isConnected ? topOf(lead.host) : topOf(lead.parent) + lead.offset;
  return Math.max(0, group - (topOf(host) - top) - extra);
};

/** What replaced the first placeholder of a run and those after it that are gone, when it is one block for each. */
const blocksOf = (h: Held): Element[] => {
  if (h.prev && !h.prev.isConnected) return [];
  const next = [...h.run, h.after].find((e) => e?.isConnected) ?? null;
  const n = h.run.indexOf(next as Element);
  const out: Element[] = [];
  let e = h.prev ? h.prev.nextElementSibling : h.parent.firstElementChild;
  for (; e && e !== next; e = e.nextElementSibling) out.push(e);
  return out.length === (n < 0 ? h.run.length : n) + 1 ? out : [];
};

/** Watches `root` until the returned function is called. `name` tells a second root on the page apart. */
export function holdHeights(root: HTMLElement, name = ""): () => void {
  let heights = read();
  const waiting = new Map<HTMLElement, Held>();
  // answered, not measured for good yet
  let answered: Held[] = [];

  const start = (el: HTMLElement) => {
    if (waiting.has(el) || !el.parentElement || el.parentElement.closest(BUSY)) return;
    const at = pathOf(root, el);
    const keys = pageKeys().map((k) => `${k}|${name}${at}`);
    let host: Element = el;
    while (
      host.parentElement &&
      host.parentElement.parentElement !== root &&
      host.parentElement !== root &&
      host.parentElement.childElementCount === 1
    )
      host = host.parentElement;
    const run: Element[] = [];
    let after = host.nextElementSibling;
    for (; after?.matches(BUSY); after = after.nextElementSibling) run.push(after);
    // the first of the placeholders it stands with
    const lead = [...waiting.values()].find((h) => h.run.includes(host));
    const box = host as HTMLElement;
    const own: Held["own"] = [el.style.height, el.style.overflow, box.style.display];
    const held: Held = {
      el,
      page: location.pathname,
      keys,
      host,
      extra: Math.max(0, heightOf(host) - heightOf(el)),
      own,
      parent: host.parentElement as Element,
      prev: host.previousElementSibling,
      offset: topOf(host) - topOf(host.parentElement as Element),
      run,
      after,
      lead,
    };
    waiting.set(el, held);
    const known = (ks: string[], suffix = "") =>
      ks.map((k) => heights.get(k + suffix)).find((x) => x !== undefined);
    let h = known(keys);
    if (h === undefined) {
      // only the height of a group is known (its placeholders became another number of blocks): the last one takes what
      // the others leave
      const { run: others, keys: ks, extra } = lead ?? held;
      const at = others.indexOf(host);
      for (let n = others.length; n > Math.max(0, at); n--) {
        const all = known(ks, `+${n}`);
        const end = others[n - 1];
        if (all === undefined || !end) continue;
        if (host !== end) return;
        held.group = all + extra;
        h = rest(held);
        break;
      }
    }
    if (h === undefined) {
      el.dataset.unmeasured = "";
      return;
    }
    el.style.height = `${h}px`;
    el.style.overflow = "clip";
    // nothing came the last time: no gap either
    if (h === 0) box.style.display = "none";
  };

  /**
   * The height the placeholder should have had: its own when it is still there, or of what replaced it. When the n
   * placeholders after it are gone too, each block is matched to its placeholder, or, when there are more or fewer
   * blocks, `+n` is their height together, counted on the first of them.
   */
  const measure = (h: Held): [px: number, suffix: string] | null => {
    if (h.el.isConnected) return [heightOf(h.el), ""];
    if (h.host.isConnected) return [heightOf(h.host) - h.extra, ""];
    if (!h.parent.isConnected) return null;
    const next = [...h.run, h.after].find((e) => e?.isConnected);
    // what stood above it was replaced too (a card with its own menu): from where the placeholder started
    const gone = h.prev && !h.prev.isConnected;
    if (gone && h.lead) {
      const block = h.lead.host.isConnected
        ? null
        : blocksOf(h.lead)[h.lead.run.indexOf(h.host) + 1];
      return block ? [heightOf(block) - h.extra, ""] : null;
    }
    const first = h.prev && !gone ? h.prev.nextElementSibling : h.parent.firstElementChild;
    const last = next ? next.previousElementSibling : h.parent.lastElementChild;
    const n = h.run.indexOf(next as Element);
    const suffix = n === 0 || h.run.length === 0 ? "" : `+${n < 0 ? h.run.length : n}`;
    // nothing came in its place
    if (next === first || !first || !last) return [0, suffix];
    const top = gone ? topOf(h.parent) + h.offset : topOf(first);
    const block = suffix && blocksOf(h)[0];
    if (block) return [heightOf(block) - h.extra, ""];
    return [bottomOf(last) - top - h.extra, suffix];
  };

  let settled: ReturnType<typeof setTimeout> | undefined;
  const save = () => {
    let changed = false;
    // another root on the page saves too
    heights = read();
    answered = answered.filter((h) => h.page === location.pathname);
    for (const h of answered) {
      const got = measure(h);
      if (!got) continue;
      const all: [number, string][] = [got];
      if (got[1] !== "" && h.early !== undefined) all.push([h.early, ""]);
      for (const [height, suffix] of all) {
        const px = Math.max(0, Math.round(height));
        // empty here says nothing about the siblings
        for (const k of (px === 0 ? h.keys.slice(0, 1) : h.keys).map((x) => x + suffix)) {
          if (heights.get(k) !== px) changed = true;
          // the newest last: the oldest pages are the ones forgotten
          heights.delete(k);
          heights.set(k, px);
        }
      }
    }
    // measured again with the next answer: parts still loading may resize what is above
    if (waiting.size === 0) answered = [];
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
    let changed = false;
    for (const [el, h] of waiting) {
      if (el.isConnected && el.matches(BUSY)) continue;
      waiting.delete(el);
      [el.style.height, el.style.overflow, (h.host as HTMLElement).style.display] = h.own;
      delete el.dataset.unmeasured;
      if (h.run.length > 0) {
        const now = measure(h);
        if (now?.[1] === "") h.early = now[0];
      }
      answered.push(h);
      changed = true;
    }
    if (!changed) return;
    // one of a group answered: the last one takes what it left, so that nothing below moves
    for (const [el, h] of waiting) if (h.group !== undefined) el.style.height = `${rest(h)}px`;
    clearTimeout(settled);
    settled = setTimeout(save, SETTLE_MS);
  };

  for (const el of root.querySelectorAll<HTMLElement>(BUSY)) start(el);
  const observer = new MutationObserver(onChange);
  observer.observe(root, {
    childList: true,
    subtree: true,
    attributes: true,
    attributeFilter: ["aria-busy"],
  });
  return () => {
    clearTimeout(settled);
    observer.disconnect();
  };
}
