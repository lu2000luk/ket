// Autocapture beyond 02 §3.1's v1 rows: outbound links, downloads, scroll depth, dead clicks,
// `data-ket-*` controls, opted-in form values, and the `$pageview` / `$pageleave` review fixes.
import { afterEach, beforeEach, describe, expect, test, vi } from "vitest";
import { autocapture } from "../src/autocapture/index.ts";
import type { AutocaptureOptions } from "../src/types.ts";
import { fake } from "./helpers.ts";
import { fakeApi } from "./plugin-api.ts";

const OFF: Required<AutocaptureOptions> = {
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

const install = (sw: Partial<AutocaptureOptions>) => {
  const f = fakeApi({ ...OFF, ...sw });
  const off = autocapture(f.api) as () => void;
  const calls = () =>
    f.api.capture.mock.calls.map((c) => ({ event: c[0], props: c[1], opts: c[2] }));
  return { ...f, off, calls };
};
const click = (el: Element) =>
  el.dispatchEvent(
    new MouseEvent("click", { bubbles: true, cancelable: true, clientX: 5, clientY: 5, detail: 1 }),
  );

// happy-dom follows links: the tests only look at what was captured.
const stay = (e: Event) => e.preventDefault();
beforeEach(() => {
  history.replaceState(null, "", "http://localhost:3000/start");
  document.title = "Start";
  document.body.innerHTML = "";
  document.addEventListener("click", stay);
});
afterEach(() => {
  document.removeEventListener("click", stay);
  history.replaceState(null, "", "http://localhost:3000/");
});

describe("links", () => {
  test("outbound links and downloads", () => {
    document.body.innerHTML = `
      <a id="out" href="https://other.example.com/pricing?token=x&ref=1">o</a>
      <a id="in" href="/inside">i</a>
      <a id="pdf" href="/files/Report%202026.pdf">p</a>
      <a id="dl" href="/export" download="data.csv">d</a>
      <a id="mail" href="mailto:a@b.c">m</a>
      <div data-ket-no-capture><a id="hidden" href="https://other.example.com/">h</a></div>`;
    const { calls, off } = install({ outboundLinks: true, downloads: true });
    for (const id of ["out", "in", "pdf", "dl", "mail", "hidden"])
      click(document.getElementById(id) as Element);
    expect(calls()).toEqual([
      {
        event: "$outbound_click",
        props: {
          $href: "https://other.example.com/pricing?ref=1",
          $link_domain: "other.example.com",
          $current_url: "http://localhost:3000/start",
        },
        opts: undefined,
      },
      {
        event: "$file_download",
        props: {
          $href: "http://localhost:3000/files/Report%202026.pdf",
          $file_name: "Report 2026.pdf",
          $file_ext: "pdf",
          $current_url: "http://localhost:3000/start",
        },
        opts: undefined,
      },
      {
        event: "$file_download",
        props: {
          $href: "http://localhost:3000/export",
          $file_name: "data.csv",
          $current_url: "http://localhost:3000/start",
        },
        opts: undefined,
      },
    ]);
    off();
  });

  test("a malformed escape in a download name keeps the raw name instead of throwing", () => {
    document.body.innerHTML = `<a id="bad" href="/f/r%E0.pdf">b</a>`;
    const { calls, off } = install({ downloads: true });
    click(document.getElementById("bad") as Element);
    expect(calls()[0]).toMatchObject({
      event: "$file_download",
      props: { $file_name: "r%E0.pdf" },
    });
    off();
  });
});

describe("data-ket-* controls and forms", () => {
  test("data-ket-event names a click or submit event with data-ket-prop-* properties", () => {
    document.body.innerHTML = `
      <button id="b" data-ket-event="Plan picked" data-ket-prop-plan="pro" data-ket-prop-seats="3"><span id="s">Pro</span></button>
      <button id="r" data-ket-event="$reserved">x</button>
      <form id="f" name="signup" action="/join?email=a@b.c" data-ket-event="Signed up" data-ket-prop-source="hero">
        <input name="email" value="a@b.c">
        <input name="plan" value="pro" data-ket-capture-value>
        <input name="pw" type="password" value="hunter2" data-ket-capture-value>
        <input type="checkbox" name="news" value="yes" data-ket-capture-value>
      </form>`;
    const { calls, off } = install({ clicks: true, forms: true });
    click(document.getElementById("s") as Element);
    click(document.getElementById("r") as Element);
    (document.getElementById("f") as HTMLFormElement).dispatchEvent(
      new Event("submit", { bubbles: true }),
    );
    const c = calls();
    expect(c.find((x) => x.event === "Plan picked")?.props).toEqual({
      plan: "pro",
      seats: "3",
      $current_url: "http://localhost:3000/start",
    });
    expect(c.some((x) => x.event === "$reserved")).toBe(false);
    const submit = c.find((x) => x.props.$event_type === "submit");
    expect(submit?.props).toMatchObject({
      $form_name: "signup",
      $form_action: "http://localhost:3000/join",
      $form_values: { plan: "pro" },
    });
    expect(JSON.stringify(c)).not.toMatch(/hunter2|a@b\.c/);
    expect(c.find((x) => x.event === "Signed up")?.props).toMatchObject({ source: "hero" });
    off();
  });
});

describe("dead clicks", () => {
  test("$dead_click when nothing changes for 2.5 s; none after a DOM change or navigation", async () => {
    fake();
    document.body.innerHTML = `<button id="dead">d</button><button id="live">l</button>`;
    const { calls, off, advance } = install({ deadClicks: true });
    const live = document.getElementById("live") as Element;
    live.addEventListener("click", () => live.setAttribute("aria-pressed", "true"));
    const step = (ms: number) => {
      advance(ms);
      vi.advanceTimersByTime(ms);
    };
    step(10);
    click(live);
    await Promise.resolve(); // the MutationObserver records the change
    step(2500);
    expect(calls().filter((x) => x.event === "$dead_click")).toHaveLength(0);
    step(100);
    click(document.getElementById("dead") as Element);
    step(2500);
    expect(
      calls()
        .filter((x) => x.event === "$dead_click")
        .map((x) => x.props.$elements_chain),
    ).toEqual(['button:id="dead"nth-child="1";body:nth-child="2"']);
    off();
  });
});

describe("pageviews and scroll depth", () => {
  const setScroll = (y: number, height: number) => {
    Object.defineProperty(document.documentElement, "scrollHeight", {
      value: height,
      configurable: true,
    });
    Object.defineProperty(window, "innerHeight", { value: 1000, configurable: true });
    Object.defineProperty(window, "scrollY", { value: y, configurable: true });
  };
  afterEach(() => {
    delete (document.documentElement as { scrollHeight?: number }).scrollHeight;
    delete (window as { scrollY?: number }).scrollY;
  });

  test("$scroll_depth once per milestone per page", () => {
    setScroll(0, 4000);
    const { calls, off } = install({ pageviews: true, scrollDepth: true });
    setScroll(1000, 4000);
    window.dispatchEvent(new Event("scroll"));
    setScroll(3000, 4000);
    window.dispatchEvent(new Event("scroll"));
    window.dispatchEvent(new Event("scroll"));
    expect(
      calls()
        .filter((c) => c.event === "$scroll_depth")
        .map((c) => c.props.$scroll_pct),
    ).toEqual([25, 50, 75, 100]);
    off();
  });

  test("an SPA $pageview has the new title; $pageleave keeps the left page's height", () => {
    fake();
    setScroll(0, 3000);
    const { calls, off } = install({ pageviews: true });
    setScroll(500, 3000);
    window.dispatchEvent(new Event("scroll"));
    // popstate: the next page is already in the document (shorter), the title comes later.
    setScroll(0, 1200);
    history.replaceState(null, "", "/next");
    window.dispatchEvent(new PopStateEvent("popstate"));
    document.title = "Next";
    vi.advanceTimersByTime(0);
    const leave = calls().find((c) => c.event === "$pageleave");
    expect(leave?.props).toMatchObject({ $doc_height: 3000, $prev_pageview_max_scroll_pct: 50 });
    const view = calls().filter((c) => c.event === "$pageview")[1];
    expect(view.props).toMatchObject({
      $current_url: "http://localhost:3000/next",
      $title: "Next",
    });
    expect(typeof view.opts?.ts).toBe("number");
    off();
  });

  test("back from a hide: the page resumes without a new $pageview", () => {
    fake();
    const { calls, off, hide, advance } = install({ pageviews: true });
    advance(100);
    Object.defineProperty(document, "hidden", { value: true, configurable: true });
    hide();
    advance(5000);
    Object.defineProperty(document, "hidden", { value: false, configurable: true });
    document.dispatchEvent(new Event("visibilitychange"));
    advance(300);
    history.pushState(null, "", "/other");

    vi.advanceTimersByTime(0);
    const evs = calls().map((c) => [c.event, c.props.$prev_pageview_duration_ms]);
    expect(evs).toEqual([
      ["$pageview", undefined],
      ["$pageleave", 100],
      ["$pageleave", 300],
      ["$pageview", undefined],
    ]);
    delete (document as { hidden?: boolean }).hidden;
    off();
  });
});
