import type { KetPluginApi } from "../types.ts";
import { cleanUrl, firstTouch } from "./url.ts";

const docHeight = () => document.documentElement.scrollHeight;
// Reads only, so the scroll listener never forces a layout.
const bottom = () => window.scrollY + window.innerHeight;

/**
 * `$pageview` on install and on every URL change through `history.pushState/replaceState` or
 * `popstate`; `$pageleave` for the previous page before each SPA navigation and once on page hide.
 */
export function pageviewsPlugin(api: KetPluginApi): () => void {
  let href = "";
  let url = "";
  let start = 0;
  let maxBottom = 0;
  let left = true;
  let first = true;

  const view = () => {
    const prev = url;
    href = location.href;
    url = cleanUrl(href);
    start = api.now();
    maxBottom = bottom();
    left = false;
    // An SPA navigation's referrer is the previous page, not the document's.
    const referrer = prev || cleanUrl(document.referrer);
    api.capture(
      "$pageview",
      { $current_url: url, $title: document.title, $referrer: referrer },
      first ? { setOnce: firstTouch(url, referrer) } : {},
    );
    first = false;
  };

  const leave = () => {
    if (left) return;
    left = true;
    const h = docHeight();
    api.capture("$pageleave", {
      $current_url: url,
      $prev_pageview_duration_ms: Math.max(0, api.now() - start),
      $prev_pageview_max_scroll_pct: h ? Math.min(100, Math.round((maxBottom / h) * 100)) : 100,
      $doc_height: h,
    });
  };

  const nav = () => {
    if (location.href === href) return;
    leave();
    view();
  };

  const onScroll = () => {
    const b = bottom();
    if (b > maxBottom) maxBottom = b;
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
  const offHide = api.onHide(leave);
  view();

  return () => {
    on = false;
    // Another script may have wrapped ours since: then our wrapper stays, as a no-op.
    if (history.pushState === wPush) history.pushState = push;
    if (history.replaceState === wReplace) history.replaceState = replace;
    window.removeEventListener("popstate", nav);
    window.removeEventListener("scroll", onScroll);
    offHide();
  };
}
