// biome-ignore-all lint/correctness/noComponentHookFactories: test probes are defined next to the test that uses them
import { init, type Ket, type KetEvent, type KetOptions } from "@ket/js";
import { act, cleanup, render, screen, waitFor } from "@testing-library/react";
import { hydrateRoot } from "react-dom/client";
import { renderToString } from "react-dom/server";
import { afterEach, describe, expect, test, vi } from "vitest";
import {
  KetErrorBoundary,
  KetFeature,
  KetProvider,
  ketRootErrorHandlers,
  useComputed,
  useConsent,
  useFlags,
  useFlagsReady,
  useKetIdentify,
  useKetPageview,
} from "../src/index.tsx";

let n = 0;
const seen: KetEvent[] = [];
const clients: Ket[] = [];
const JSONH = { "content-type": "application/json" };

/** A mock edge: evaluate answers `flags()`, computed polling answers `computed()`, the rest 200. */
function edge(
  flags: () => Record<string, unknown> = () => ({}),
  computed: () => unknown[] = () => [],
) {
  const f = vi.fn(async (url: string | URL, _init?: RequestInit) => {
    const path = new URL(String(url)).pathname;
    const body =
      path === "/f/v1/evaluate"
        ? { version: 1, flags: flags() }
        : path === "/c/v1/values:batch_get"
          ? { items: computed() }
          : { accepted: 1 };
    return new Response(JSON.stringify(body), { headers: JSONH });
  });
  vi.stubGlobal("fetch", f);
  return f;
}

const make = (o: Partial<KetOptions> = {}) => {
  const k = init(`ket_pk_hooks${++n}`, {
    host: "https://ket.test",
    persistence: "memory",
    consent: "granted",
    autocapture: false,
    crashes: false,
    flushIntervalMs: 3_600_000,
    beforeSend: (e: KetEvent) => {
      seen.push(e);
      return e;
    },
    ...o,
  });
  clients.push(k);
  return k;
};

afterEach(async () => {
  cleanup();
  for (const c of clients.splice(0)) await c.shutdown();
  seen.length = 0;
  vi.unstubAllGlobals();
});

const on = (value: unknown, variant = "on") => ({ value, variant, reason: "SPLIT" });

describe("consent hook", () => {
  test("useConsent re-renders on decisions and records them", async () => {
    edge();
    const ket = make({ consent: "pending" });
    const Probe = () => {
      const c = useConsent();
      return (
        <button type="button" onClick={() => c.set({ analytics: true }, { source: "settings" })}>
          {`${c.state.analytics}/${c.state.marketing}`}
        </button>
      );
    };
    render(
      <KetProvider client={ket}>
        <Probe />
      </KetProvider>,
    );
    expect(screen.getByRole("button").textContent).toBe("pending/pending");
    act(() => screen.getByRole("button").click());
    await waitFor(() => expect(screen.getByRole("button").textContent).toBe("granted/denied"));
    expect(ket.consent.decidedAt).not.toBeNull();
  });
});

describe("flag hooks", () => {
  test("useFlags follows every flag without logging exposures", async () => {
    let flags: Record<string, unknown> = { a: on(true), b: on("x", "x") };
    edge(() => flags);
    const ket = make();
    const Probe = () => <p>{Object.keys(useFlags()).sort().join(",") || "none"}</p>;
    render(
      <KetProvider client={ket}>
        <Probe />
      </KetProvider>,
    );
    await waitFor(() => expect(screen.getByText("a,b")).toBeTruthy());
    flags = { a: on(true) };
    await act(() => ket.flags.refresh());
    expect(screen.getByText("a")).toBeTruthy();
    await ket.flush();
    expect(seen.filter((e) => e.event === "$flag_exposure")).toEqual([]);
  });

  test("KetFeature shows `loading` until the first values, then the variant's children", async () => {
    let release!: () => void;
    const gate = new Promise<void>((r) => {
      release = r;
    });
    const f = vi.fn(async (url: string | URL, _init?: RequestInit) => {
      if (new URL(String(url)).pathname === "/f/v1/evaluate") await gate;
      return new Response(JSON.stringify({ version: 1, flags: { color: on("blue", "blue") } }), {
        headers: JSONH,
      });
    });
    vi.stubGlobal("fetch", f);
    const ket = make();
    render(
      <KetProvider client={ket}>
        <KetFeature flag="color" variant="blue" loading={<i>wait</i>} fallback={<i>other</i>}>
          <b>blue</b>
        </KetFeature>
      </KetProvider>,
    );
    expect(screen.getByText("wait")).toBeTruthy();
    release();
    await waitFor(() => expect(screen.getByText("blue")).toBeTruthy());
  });

  test("useFlagsReady is true at once with a bootstrap", () => {
    edge();
    const ket = make({ bootstrap: { flags: { a: true } } });
    const Probe = () => <p>{String(useFlagsReady())}</p>;
    render(
      <KetProvider
        client={ket}
        options={{ host: "https://ket.test", bootstrap: { flags: { a: true } } }}
      >
        <Probe />
      </KetProvider>,
    );
    expect(screen.getByText("true")).toBeTruthy();
  });
});

describe("identity and pageviews", () => {
  test("useKetIdentify identifies on a user, resets on logout; useKetPageview sends one per path", async () => {
    edge();
    const ket = make();
    const App = ({ user, path }: { user: string | null | undefined; path: string }) => {
      useKetIdentify(user, { set: { plan: "pro" }, userToken: "t.o.k" });
      useKetPageview(path);
      return null;
    };
    const { rerender } = render(
      <KetProvider client={ket}>
        <App user={undefined} path="/a" />
      </KetProvider>,
    );
    expect(ket.appUserId).toBeNull();
    rerender(
      <KetProvider client={ket}>
        <App user="u_1" path="/a" />
      </KetProvider>,
    );
    expect(ket.appUserId).toBe("u_1");
    expect(ket.ai.headers()["ket-user-token"]).toBe("t.o.k");
    const anon = ket.anonymousId;
    rerender(
      <KetProvider client={ket}>
        <App user={null} path="/b" />
      </KetProvider>,
    );
    expect(ket.appUserId).toBeNull();
    expect(ket.anonymousId).not.toBe(anon);
    await ket.flush();
    expect(seen.filter((e) => e.event === "$pageview")).toHaveLength(2);
    expect(seen.find((e) => e.event === "$identify")?.set).toEqual({ plan: "pro" });
  });
});

describe("useComputed", () => {
  test("null first, then the value from /c/v1", async () => {
    edge(undefined, () => [{ key: "limit", user: null, value: 7, version: 2 }]);
    const ket = make();
    const Probe = () => <p>{`limit:${useComputed<number>("limit") ?? "none"}`}</p>;
    render(
      <KetProvider client={ket}>
        <Probe />
      </KetProvider>,
    );
    expect(screen.getByText("limit:none")).toBeTruthy();
    await waitFor(() => expect(screen.getByText("limit:7")).toBeTruthy());
  });
});

describe("crash reporting", () => {
  test("KetErrorBoundary sends a ket.crash envelope with the component stack", async () => {
    const f = edge();
    const ket = make();
    const Boom = () => {
      throw new Error("kaboom");
    };
    const err = vi.spyOn(console, "error").mockImplementation(() => {});
    render(
      <KetProvider client={ket}>
        <KetErrorBoundary fallback={<p>broken</p>}>
          <Boom />
        </KetErrorBoundary>
      </KetProvider>,
    );
    err.mockRestore();
    await waitFor(() =>
      expect(f.mock.calls.some(([u]) => new URL(String(u)).pathname === "/i/v1/envelope")).toBe(
        true,
      ),
    );
    const call = f.mock.calls.find(([u]) => new URL(String(u)).pathname === "/i/v1/envelope");
    const body = String((call?.[1] as RequestInit | undefined)?.body);
    const crash = JSON.parse(body.split("\n")[2]);
    expect(crash).toMatchObject({ handled: true, exception: [{ type: "Error", value: "kaboom" }] });
    expect(typeof crash.extra.$component_stack).toBe("string");
  });

  test("ketRootErrorHandlers maps React 19 root errors to handled and unhandled crashes", () => {
    const ket = { captureException: vi.fn() } as unknown as Ket;
    const h = ketRootErrorHandlers(ket);
    const e = new Error("x");
    h.onUncaughtError(e, { componentStack: "at A" });
    h.onCaughtError(e, {});
    expect((ket.captureException as ReturnType<typeof vi.fn>).mock.calls).toEqual([
      [e, { handled: false, $component_stack: "at A" }],
      [e, { handled: true, $component_stack: "" }],
    ]);
  });
});

describe("server rendering and hydration", () => {
  test("useFlags, useFlagsReady, useComputed and KetFeature loading render alike on server and client", async () => {
    const f = edge(() => ({ a: on(true) }));
    const options: KetOptions = { host: "https://ket.test", bootstrap: { flags: { a: true } } };
    const Probe = () => {
      const all = useFlags();
      const ready = useFlagsReady();
      const v = useComputed("limit");
      return <p>{`${Object.keys(all).join(",")}/${ready}/${v ?? "none"}`}</p>;
    };
    const tree = (
      <>
        <Probe />
        <KetFeature flag="a" loading={<i>wait</i>}>
          <b>on</b>
        </KetFeature>
      </>
    );
    const w = window;
    vi.stubGlobal("window", undefined);
    const html = renderToString(
      <KetProvider apiKey="ket_pk_ssr2" options={options}>
        {tree}
      </KetProvider>,
    );
    vi.stubGlobal("window", w);
    expect(html).toContain("a/true/none");
    expect(html).toContain("<b>on</b>");
    expect(f).not.toHaveBeenCalled();

    const ket = make({ bootstrap: options.bootstrap });
    const el = document.createElement("div");
    el.innerHTML = html;
    document.body.append(el);
    const onRecoverableError = vi.fn();
    let root: ReturnType<typeof hydrateRoot> | undefined;
    await act(async () => {
      root = hydrateRoot(
        el,
        <KetProvider client={ket} options={options}>
          {tree}
        </KetProvider>,
        { onRecoverableError },
      );
    });
    expect(onRecoverableError).not.toHaveBeenCalled();
    act(() => root?.unmount());
    el.remove();
  });
});
