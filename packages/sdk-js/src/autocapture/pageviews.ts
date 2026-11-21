import type { KetPluginApi } from "../types.ts";
import { cleanUrl, firstTouch } from "./url.ts";

const docHeight = () => document.documentElement.scrollHeight;
const bottom = () => window.scrollY + window.innerHeight;
const DEPTHS = [25, 50, 75, 100];

/**
 * `$pageview` on install and on every URL change through `history.pushState/replaceState` or
 * `popstate`; `$pageleave` for the previous page before each SPA navigation and on page hide.
 *
 * - An SPA `$pageview` is captured one task after the URL change (with the time of the change), so
 *   `$title` is the new page's: routers set the title after they render. A navigation or hide in
 *   between sends it first.
 * - `$doc_height` of an SPA `$pageleave` is the height last read while the page was shown (at its
 *   view and on each scroll), not the next page's; on page hide it is read then.
 * - A tab that comes back after a hide resumes the page without a new `$pageview`: the next
 *   `$pageleave` reports the time since it came back and the depth reached since the view.
 * - `scrollDepth`: `$scroll_depth` (`$scroll_pct` 25/50/75/100) the first time a scroll reaches it.
 */
export function pageviewsPlugin(api: KetPluginApi): () => void {
  const depth = api.autocapture.scrollDepth;
  let href = "";
  let url = "";
  let start = 0;
  let maxBottom = 0;
  let height = 0;
  let reached = 0;
  let left = true;
  let first = true;
  let pending: (() => void) | undefined;
  let pendingT: ReturnType<typeof setTimeout> | undefined;

  const sendPending = () => {
    clearTimeout(pendingT);
    const p = pending;
    pending = undefined;
    p?.();
  };

  const view = (spa: boolean) => {
    const prev = url;
    href = location.href;
    url = cleanUrl(href);
    start = api.now();
    maxBottom = bottom();
    height = docHeight();
    reached = 0;
    left = false;
    // An SPA navigation's referrer is the previous page, not the document's.
    const referrer = prev || cleanUrl(document.referrer);
    const props = { $current_url: url, $referrer: referrer };
    const setOnce = first ? firstTouch(url, referrer) : undefined;
    const ts = start;
    first = false;
    const send = () =>
      api.capture(
        "$pageview",
        { ...props, $title: document.title },
        setOnce ? { setOnce } : spa ? { ts } : {},
      );
    if (!spa) return send();
    pending = send;
    pendingT = setTimeout(sendPending, 0);
  };

  const leave = (live: boolean) => {
    sendPending();
    if (left) return;
    left = true;
    const h = live ? docHeight() : height || docHeight();
    api.capture("$pageleave", {
      $current_url: url,
      $prev_pageview_duration_ms: Math.max(0, api.now() - start),
      $prev_pageview_max_scroll_pct: h ? Math.min(100, Math.round((maxBottom / h) * 100)) : 100,
      $doc_height: h,
    });
  };

  const nav = () => {
    if (location.href === href) return;
    leave(false);
    view(true);
  };

  const onScroll = () => {
    const b = bottom();
    if (b > maxBottom) maxBottom = b;
    // Reading the height in a scroll handler is cheap: scrolling does not invalidate layout.
    height = docHeight();
    if (!depth || !height) return;
    const pct = Math.min(100, (maxBottom / height) * 100);
    for (const d of DEPTHS)
      if (d > reached && pct >= d) {
        reached = d;
        api.capture("$scroll_depth", { $current_url: url, $scroll_pct: d, $doc_height: height });
      }
  };

  // Back from a hide: same page, a new visible stretch.
  const onVisible = () => {
    if (document.hidden || !left || location.href !== href) return;
    left = false;
    start = api.now();
  };

  let on = true;
  const push = history.pushState;
  const replace = history.replaceState;
  const wrap = (f: History["pushState"]): History["pushState"] =>
    function (this: History, ...a) {
      const r = f.apply(this, a);
      if (on) nav();
      return r;
    };
  const wPush = wrap(push);
  const wReplace = wrap(replace);
  history.pushState = wPush;
  history.replaceState = wReplace;
  window.addEventListener("popstate", nav);
  window.addEventListener("scroll", onScroll, { passive: true });
  document.addEventListener("visibilitychange", onVisible);
  const offHide = api.onHide(() => leave(true));
  view(false);

  return () => {
    on = false;
    sendPending();
    // Another script may have wrapped ours since: then our wrapper stays, as a no-op.
    if (history.pushState === wPush) history.pushState = push;
    if (history.replaceState === wReplace) history.replaceState = replace;
    window.removeEventListener("popstate", nav);
    window.removeEventListener("scroll", onScroll);
    document.removeEventListener("visibilitychange", onVisible);
    offHide();
  };
}
