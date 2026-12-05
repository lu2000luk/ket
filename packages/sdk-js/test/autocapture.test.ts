import type { Props } from "@ket/wire";
import { afterEach, beforeEach, describe, expect, test, vi } from "vitest";
import { autocapture } from "../src/autocapture/index.ts";
import { elementsChain } from "../src/autocapture/interactions.ts";
import { cleanUrl } from "../src/autocapture/url.ts";
import type { AutocaptureOptions, CaptureOptions, KetPluginApi } from "../src/types.ts";
import { fake, mk, mockEdge } from "./helpers.ts";
import { fakeApi } from "./plugin-api.ts";

const OFF = {
  pageviews: false,
  clicks: false,
  forms: false,
  rageClicks: false,
  heatmaps: false,
  webVitals: false,
  outboundLinks: false,
  downloads: false,
  scrollDepth: false,
  deadClicks: false,
};

type Call = { event: string; props: Props; opts?: CaptureOptions };

/** Installs the autocapture plugin against a recording api. */
function install(sw: AutocaptureOptions) {
  const calls: Call[] = [];
  const hides = new Set<() => void>();
  const api = {
    ket: {} as KetPluginApi["ket"],
    options: { host: "https://ket.test" },
    autocapture: { ...OFF, ...sw },
    capture: (event: string, props: Props = {}, opts?: CaptureOptions) =>
      calls.push({ event, props, ...(opts ? { opts } : {}) }),
    onHide(cb: () => void) {
      hides.add(cb);
      return () => void hides.delete(cb);
    },
    onEvent: () => () => {},
    now: () => Date.now(),
    state: () => fakeApi().api.state(),
    log: () => {},
  } satisfies KetPluginApi;
  const off = autocapture(api) as () => void;
  return {
    calls,
    hides,
    off,
    hide: () => {
      for (const cb of hides) cb();
    },
  };
}

const click = (el: Element, x = 10, y = 10) =>
  el.dispatchEvent(new MouseEvent("click", { bubbles: true, clientX: x, clientY: y, detail: 1 }));

let pushState: History["pushState"];
beforeEach(() => {
  pushState = history.pushState;
  history.replaceState(null, "", "http://localhost:3000/start");
  document.title = "Start";
  document.body.innerHTML = "";
});
afterEach(() => {
  history.replaceState(null, "", "http://localhost:3000/");
});

describe("pageviews", () => {
  test("$pageview on install with first-touch set_once and the denylisted params stripped", () => {
    history.replaceState(
      null,
      "",
      "http://localhost:3000/p?utm_source=news&utm_campaign=fall&token=s3cret&Email=a%40b.c&x=1",
    );
    const { calls, off } = install({ pageviews: true });
    const url = "http://localhost:3000/p?utm_source=news&utm_campaign=fall&x=1";
    expect(calls).toEqual([
      {
        event: "$pageview",
        props: { $current_url: url, $title: "Start", $referrer: "" },
        opts: {
          setOnce: {
            $initial_current_url: url,
            $initial_referrer: "$direct",
            $initial_referring_domain: "$direct",
            $initial_utm_source: "news",
            $initial_utm_campaign: "fall",
          },
        },
      },
    ]);
    off();
  });

  test("a referral share link's ket_ref is the set-once $referred_by", () => {
    history.replaceState(null, "", "http://localhost:3000/signup?ket_ref=7kq2m9xa");
    const { calls, off } = install({ pageviews: true });
    expect(calls[0]?.opts?.setOnce?.$referred_by).toBe("7KQ2M9XA");
    off();
  });

  test("SPA navigation: pushState, replaceState and popstate each leave, then view", () => {
    fake();
    const { calls, off } = install({ pageviews: true });
    vi.advanceTimersByTime(1500);
    history.pushState(null, "", "/a?code=1");
    vi.advanceTimersByTime(200);
    history.replaceState(null, "", "/b");
    history.replaceState(null, "", "/b"); // same URL: nothing
    history.pushState(null, "", "/c");
    window.dispatchEvent(new PopStateEvent("popstate"));
    history.replaceState(null, "", "/d"); // popstate after a real URL change
    window.dispatchEvent(new PopStateEvent("popstate"));
    vi.advanceTimersByTime(0); // the last SPA $pageview waits one task for the new title

    expect(calls.map((c) => `${c.event} ${c.props.$current_url}`)).toEqual([
      "$pageview http://localhost:3000/start",
      "$pageleave http://localhost:3000/start",
      "$pageview http://localhost:3000/a",
      "$pageleave http://localhost:3000/a",
      "$pageview http://localhost:3000/b",
      "$pageleave http://localhost:3000/b",
      "$pageview http://localhost:3000/c",
      "$pageleave http://localhost:3000/c",
      "$pageview http://localhost:3000/d",
    ]);
    expect(calls[1].props.$prev_pageview_duration_ms).toBe(1500);
    expect(calls[3].props.$prev_pageview_duration_ms).toBe(200);
    // set_once only on the first pageview of the load.
    expect(calls.filter((c) => c.opts?.setOnce)).toHaveLength(1);
    off();
  });

  test("$pageleave on hide, once per pageview, with scroll depth and doc height", () => {
    fake();
    Object.defineProperty(document.documentElement, "scrollHeight", {
      value: 4000,
      configurable: true,
    });
    Object.defineProperty(window, "innerHeight", { value: 1000, configurable: true });
    const { calls, hide, off } = install({ pageviews: true });
    Object.defineProperty(window, "scrollY", { value: 1000, configurable: true });
    window.dispatchEvent(new Event("scroll"));
    Object.defineProperty(window, "scrollY", { value: 400, configurable: true });
    window.dispatchEvent(new Event("scroll"));
    vi.advanceTimersByTime(42);
    hide();
    hide();
    expect(calls.slice(1)).toEqual([
      {
        event: "$pageleave",
        props: {
          $current_url: "http://localhost:3000/start",
          $prev_pageview_duration_ms: 42,
          $prev_pageview_max_scroll_pct: 50,
          $doc_height: 4000,
        },
      },
    ]);
    off();
    delete (document.documentElement as { scrollHeight?: number }).scrollHeight;
    delete (window as { scrollY?: number }).scrollY;
  });

  test("teardown restores history and removes listeners", () => {
    const { calls, hides, off } = install({ pageviews: true });
    expect(history.pushState).not.toBe(pushState);
    off();
    expect(history.pushState).toBe(pushState);
    expect(hides.size).toBe(0);
    history.pushState(null, "", "/after");
    window.dispatchEvent(new PopStateEvent("popstate"));
    window.dispatchEvent(new Event("scroll"));
    expect(calls).toHaveLength(1);
  });
});

describe("cleanUrl", () => {
  test("strips denylisted and token-like params from the query and the fragment", () => {
    expect(cleanUrl("https://a.test/r?token=1&plan=pro&access_token=2")).toBe(
      "https://a.test/r?plan=pro",
    );
    expect(cleanUrl("https://a.test/cb#access_token=x&id_token=y&state=s")).toBe(
      "https://a.test/cb#state=s",
    );
    expect(cleanUrl("https://a.test/docs#section-2")).toBe("https://a.test/docs#section-2");
    expect(cleanUrl("https://a.test/p?promo_code=x")).toBe("https://a.test/p?promo_code=x");
    expect(cleanUrl("mailto:jane@corp.com?subject=hi")).toBe("mailto:");
    expect(cleanUrl("tel:+15551234")).toBe("tel:");
  });
});

describe("clicks", () => {
  test("$autocapture click on the nearest interactive ancestor, with chain and text", () => {
    document.body.innerHTML = `<main id="m"><p>x</p><div class="hero big">
      <a class="btn" href="/buy?token=t&plan=pro" data-x="1"><span>  Buy
      now  </span></a></div></main>`;
    const { calls, off } = install({ clicks: true });
    click(document.querySelector("span") as Element);
    expect(calls).toEqual([
      {
        event: "$autocapture",
        props: {
          $event_type: "click",
          $elements_chain:
            'a.btn:href="http://localhost:3000/buy?plan=pro"nth-child="1";div.hero.big:nth-child="2";main:id="m"nth-child="1";body:nth-child="2"',
          $el_text: "Buy now",
          $current_url: "http://localhost:3000/start",
        },
      },
    ]);
    off();
  });

  test("captures every clickable kind and ignores plain elements", () => {
    document.body.innerHTML = `<button>b</button><input type="submit" value="Pay 4111">
      <div role="button">r</div><div data-ket-capture>c</div><div id="plain">p</div>`;
    const { calls, off } = install({ clicks: true });
    for (const el of Array.from(document.body.children)) click(el);
    expect(calls.map((c) => c.props.$elements_chain?.toString().split(":")[0])).toEqual([
      "button",
      "input",
      "div",
      "div",
    ]);
    // No input values ever.
    expect(calls[1].props).not.toHaveProperty("$el_text");
    expect(JSON.stringify(calls)).not.toContain("4111");
    off();
  });

  test("text is truncated to 255 chars, masked under data-ket-mask and contenteditable", () => {
    document.body.innerHTML = `<button id="long">${"a".repeat(300)}</button>
      <div data-ket-mask><button id="m">Jane Doe</button></div>
      <div contenteditable="true"><button id="ce">secret note</button></div>`;
    const { calls, off } = install({ clicks: true });
    for (const id of ["long", "m", "ce"]) click(document.getElementById(id) as Element);
    expect(calls.map((c) => c.props.$el_text)).toEqual(["a".repeat(255), "***", "***"]);
    off();
  });

  test("masked and no-capture descendants do not leak into the text", () => {
    document.body.innerHTML = `<button id="a">Welcome <span data-ket-mask>Jane Doe</span></button>
      <div id="b" data-ket-capture href="mailto:jane@corp.com">Order <span class="ket-no-capture">4242 4242</span></div>
      <button id="c">Note <textarea>draft secret</textarea></button>`;
    const { calls, off } = install({ clicks: true });
    for (const id of ["a", "b", "c"]) click(document.getElementById(id) as Element);
    expect(calls.map((c) => c.props.$el_text)).toEqual(["Welcome ***", "Order", "Note ***"]);
    const all = JSON.stringify(calls);
    for (const leak of ["Jane", "4242", "draft", "jane@corp.com"]) expect(all).not.toContain(leak);
    expect(calls[1].props.$elements_chain).toContain('href="mailto:"');
    off();
  });

  test("keyboard and scripted clicks (detail 0) are never rage clicks", () => {
    document.body.innerHTML = `<button id="k">k</button>`;
    const { calls, off } = install({ rageClicks: true });
    const el = document.getElementById("k") as Element;
    for (let i = 0; i < 3; i++) el.dispatchEvent(new MouseEvent("click", { bubbles: true }));
    expect(calls).toEqual([]);
    off();
  });

  test("data-ket-no-capture and .ket-no-capture opt out a whole subtree", () => {
    document.body.innerHTML = `<div data-ket-no-capture><button id="a">a</button></div>
      <section class="ket-no-capture"><a href="/x" id="b"><b id="c">c</b></a></section>
      <button data-ket-no-capture id="d">d</button>`;
    const { calls, off } = install({ clicks: true, rageClicks: true });
    for (const id of ["a", "b", "c", "d", "a", "a", "a"])
      click(document.getElementById(id) as Element);
    expect(calls).toEqual([]);
    off();
  });

  test("the element chain stops at 10 elements and 1 KiB", () => {
    let html = "<span id='leaf'>x</span>";
    for (let i = 0; i < 15; i++) html = `<div class="c${i}">${html}</div>`;
    document.body.innerHTML = html;
    const leaf = document.getElementById("leaf") as Element;
    expect(elementsChain(leaf).split(";")).toHaveLength(10);
    leaf.className = "k".repeat(150);
    for (const d of Array.from(document.querySelectorAll("div"))) d.className = "z".repeat(150);
    const c = elementsChain(leaf);
    expect(new TextEncoder().encode(c).length).toBeLessThanOrEqual(1024);
    expect(c.startsWith(`span.${"k".repeat(150)}:id="leaf"`)).toBe(true);
  });
});

describe("rage clicks", () => {
  test("3 clicks within 1 s and 30 px make one $rageclick", () => {
    fake();
    document.body.innerHTML = `<div id="d">dead</div>`;
    const d = document.getElementById("d") as Element;
    const { calls, off } = install({ rageClicks: true });
    click(d, 100, 100);
    vi.advanceTimersByTime(400);
    click(d, 120, 110);
    vi.advanceTimersByTime(500);
    click(d, 110, 120);
    expect(calls).toEqual([
      {
        event: "$rageclick",
        props: {
          $elements_chain: 'div:id="d"nth-child="1";body:nth-child="2"',
          $current_url: "http://localhost:3000/start",
        },
      },
    ]);
    // The ring resets: a 4th click alone does not repeat it.
    click(d, 110, 120);
    expect(calls).toHaveLength(1);
    off();
  });

  test("clicks too slow or too far apart are not rage clicks", () => {
    fake();
    const { calls, off } = install({ rageClicks: true });
    const b = document.body;
    click(b, 0, 0);
    vi.advanceTimersByTime(600);
    click(b, 0, 0);
    vi.advanceTimersByTime(600); // the first click is now 1.2 s old
    click(b, 0, 0);
    vi.advanceTimersByTime(100);
    click(b, 31, 0); // 31 px from the rest
    click(b, 31, 0);
    expect(calls).toEqual([]);
    click(b, 31, 0);
    expect(calls.map((c) => c.event)).toEqual(["$rageclick"]);
    off();
  });
});

describe("forms", () => {
  test("submit sends field names only, change sends the field name only", () => {
    document.body.innerHTML = `<form id="f" class="signup">
      <input name="email" value="a@b.c"><input name="password" type="password" value="hunter2">
      <input type="radio" name="plan" value="pro"><input type="radio" name="plan" value="free">
      <div data-ket-no-capture><input name="hidden_one" value="x"></div>
      <textarea>no name</textarea></form>`;
    const { calls, off } = install({ forms: true });
    const f = document.getElementById("f") as HTMLFormElement;
    const pw = f.querySelector('[name="password"]') as HTMLInputElement;
    pw.value = "changed-secret";
    pw.dispatchEvent(new Event("change", { bubbles: true }));
    (f.querySelector("textarea") as Element).dispatchEvent(new Event("change", { bubbles: true }));
    f.dispatchEvent(new Event("submit", { bubbles: true, cancelable: true }));
    expect(calls).toEqual([
      {
        event: "$autocapture",
        props: {
          $event_type: "change",
          $elements_chain:
            'input:name="password"type="password"nth-child="2";form.signup:id="f"nth-child="1";body:nth-child="2"',
          $field_name: "password",
          $current_url: "http://localhost:3000/start",
        },
      },
      {
        event: "$autocapture",
        props: {
          $event_type: "change",
          $elements_chain:
            'textarea:nth-child="6";form.signup:id="f"nth-child="1";body:nth-child="2"',
          $current_url: "http://localhost:3000/start",
        },
      },
      {
        event: "$autocapture",
        props: {
          $event_type: "submit",
          $elements_chain: 'form.signup:id="f"nth-child="1";body:nth-child="2"',
          $form_fields: ["email", "password", "plan"],
          $current_url: "http://localhost:3000/start",
        },
      },
    ]);
    expect(JSON.stringify(calls)).not.toMatch(/hunter2|changed-secret|a@b\.c/);
    off();
  });
});

describe("switches, consent and teardown", () => {
  test("every switch off: nothing is captured and nothing is patched", () => {
    document.body.innerHTML = `<form><button>b</button><input name="n"></form>`;
    const { calls, off } = install({});
    expect(history.pushState).toBe(pushState);
    const b = document.querySelector("button") as Element;
    for (let i = 0; i < 3; i++) click(b);
    (document.querySelector("form") as Element).dispatchEvent(
      new Event("submit", { bubbles: true }),
    );
    history.pushState(null, "", "/x");
    expect(calls).toEqual([]);
    off();
  });

  test("each switch only enables its own events", () => {
    document.body.innerHTML = `<form><button type="button">b</button><input name="n"></form>`;
    const { calls, off } = install({ forms: true });
    click(document.querySelector("button") as Element);
    (document.querySelector("input") as Element).dispatchEvent(
      new Event("change", { bubbles: true }),
    );
    expect(calls.map((c) => c.props.$event_type)).toEqual(["change"]);
    off();
  });

  test("teardown removes the DOM listeners", () => {
    document.body.innerHTML = `<form><button>b</button><input name="n"></form>`;
    const rm = vi.spyOn(document, "removeEventListener");
    const { calls, off } = install({ clicks: true, forms: true, rageClicks: true });
    off();
    expect(rm.mock.calls.map((c) => c[0]).sort()).toEqual(["change", "click", "submit"]);
    const b = document.querySelector("button") as Element;
    for (let i = 0; i < 3; i++) click(b);
    (document.querySelector("form") as Element).dispatchEvent(
      new Event("submit", { bubbles: true }),
    );
    expect(calls).toEqual([]);
  });

  test("through init: the lazy chunk loads and $pageview reaches the edge", async () => {
    const edge = mockEdge();
    const ket = mk({ consent: "granted", autocapture: { pageviews: true, clicks: false } });
    await vi.waitFor(() => expect(history.pushState).not.toBe(pushState));
    await ket.flush();
    expect(edge.kpk()[0].events.map((e) => e.event)).toEqual(["$pageview"]);
    await ket.shutdown();
    expect(history.pushState).toBe(pushState);
  });

  test("through init: denied consent sends nothing", async () => {
    const edge = mockEdge();
    const ket = mk({ consent: "denied", autocapture: true });
    await vi.waitFor(() => expect(history.pushState).not.toBe(pushState));
    click(document.body);
    await ket.flush();
    expect(edge.batches()).toEqual([]);
  });
});
