// biome-ignore-all lint/correctness/noComponentHookFactories: test probes are defined next to the test that uses them
import { init, type Ket, type KetEvent } from "@ket/js";
import { init as serverInit } from "@ket/js/node";
import { act, cleanup, render, screen, waitFor } from "@testing-library/react";
import { hydrateRoot } from "react-dom/client";
import { renderToString } from "react-dom/server";
import { afterEach, describe, expect, test, vi } from "vitest";
import {
  KetErrorBoundary,
  KetFeature,
  KetProvider,
  useConfig,
  useFlag,
  useFlagEnum,
  useFlagInt,
  useFlagPayload,
  useKet,
} from "../src/index.tsx";

let n = 0;
const keyOf = () => `ket_pk_react${++n}` as const;
const seen: KetEvent[] = [];
const clients: Ket[] = [];

/** A mock edge: `/f/v1/evaluate` answers from `values`, ingest accepts everything. */
function edge(values: () => Record<string, unknown>) {
  const f = vi.fn(async (url: string | URL) => {
    const path = new URL(String(url)).pathname;
    const body = path === "/f/v1/evaluate" ? { version: 1, flags: values() } : { accepted: 1 };
    return new Response(JSON.stringify(body), { headers: { "content-type": "application/json" } });
  });
  vi.stubGlobal("fetch", f);
  return f;
}

const make = (o: Parameters<typeof init>[1] extends infer T ? Partial<T> : never = {}) => {
  const k = init(keyOf(), {
    host: "https://ket.test",
    persistence: "memory",
    consent: "granted",
    autocapture: false,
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

describe("provider and useKet", () => {
  test("useKet returns the client; it throws outside a provider", () => {
    edge(() => ({}));
    const ket = make();
    let got: Ket | undefined;
    const Probe = () => {
      got = useKet();
      return null;
    };
    render(
      <KetProvider client={ket}>
        <Probe />
      </KetProvider>,
    );
    expect(got).toBe(ket);
    const err = vi.spyOn(console, "error").mockImplementation(() => {});
    expect(() => render(<Probe />)).toThrow(/KetProvider/);
    err.mockRestore();
  });

  test("apiKey and options create the client once, even across re-renders", () => {
    edge(() => ({}));
    const key = keyOf();
    let got: Ket | undefined;
    const Probe = () => {
      got = useKet();
      return null;
    };
    const ui = (
      <KetProvider
        apiKey={key}
        options={{ host: "https://ket.test", persistence: "memory", autocapture: false }}
      >
        <Probe />
      </KetProvider>
    );
    const { rerender } = render(ui);
    const first = got;
    rerender(ui);
    expect(got).toBe(first);
    expect(first?.anonymousId).toMatch(/^anon_/);
    clients.push(first as Ket);
  });
});

describe("flag hooks", () => {
  test("useFlag renders the bootstrap value on the first pass, then follows remote changes", async () => {
    let flags: Record<string, unknown> = { checkout: on(false, "off") };
    edge(() => flags);
    const ket = make({ bootstrap: { flags: { checkout: true } } });
    const renders: boolean[] = [];
    const Probe = () => {
      const v = useFlag("checkout");
      renders.push(v);
      return <p>{String(v)}</p>;
    };
    render(
      <KetProvider client={ket}>
        <Probe />
      </KetProvider>,
    );
    expect(renders[0]).toBe(true); // no flicker: bootstrap, synchronously
    expect(screen.getByText("true")).toBeTruthy();
    flags = { checkout: on(false, "off") };
    await act(async () => {
      await ket.flags.refresh();
    });
    expect(screen.getByText("false")).toBeTruthy();
  });

  test("useFlag returns the default until the flag exists, with an inline object default too", async () => {
    edge(() => ({ banner: on("spring", "a") }));
    const ket = make();
    const Probe = () => {
      const s = useFlag("banner", "none");
      const o = useFlagPayload("cfg", { size: 1 });
      return (
        <p>
          {s}:{o.size}
        </p>
      );
    };
    render(
      <KetProvider client={ket}>
        <Probe />
      </KetProvider>,
    );
    expect(screen.getByText("none:1")).toBeTruthy();
    await waitFor(() => expect(screen.getByText("spring:1")).toBeTruthy());
  });

  test("useFlagPayload returns an object payload", async () => {
    edge(() => ({ cfg: { value: { size: 7, tags: ["a"] }, reason: "STATIC" } }));
    const ket = make();
    const Probe = () => (
      <p>{JSON.stringify(useFlagPayload("cfg", { size: 0, tags: [] as string[] }))}</p>
    );
    render(
      <KetProvider client={ket}>
        <Probe />
      </KetProvider>,
    );
    await waitFor(() => expect(screen.getByText('{"size":7,"tags":["a"]}')).toBeTruthy());
  });

  test("rendering a flag logs one exposure", async () => {
    edge(() => ({ checkout: on(true) }));
    const ket = make();
    const Probe = () => <p>{String(useFlag("checkout"))}</p>;
    const ui = (
      <KetProvider client={ket}>
        <Probe />
      </KetProvider>
    );
    const { rerender } = render(ui);
    await waitFor(() => expect(screen.getByText("true")).toBeTruthy());
    rerender(ui);
    rerender(ui);
    const ex = seen.filter((e) => e.event === "$flag_exposure");
    expect(ex).toHaveLength(1);
    expect(ex[0].properties).toMatchObject({ $flag: "checkout", $variant: "on" });
  });
});

describe("exposures and typed hooks", () => {
  test("a control value equal to the default is exposed once it loads", async () => {
    edge(() => ({ checkout: on(false, "control") }));
    const ket = make();
    const Probe = () => <p>{String(useFlag("checkout", false))}</p>;
    render(
      <KetProvider client={ket}>
        <Probe />
      </KetProvider>,
    );
    await act(async () => {
      await ket.flags.ready();
    });
    const ex = seen.filter((e) => e.event === "$flag_exposure");
    expect(ex.map((e) => e.properties?.$variant)).toEqual(["control"]);
  });

  test("useFlagInt and useFlagEnum fall back on a wrong type", async () => {
    edge(() => ({
      n: on(4),
      bad: on(1.5),
      size: { value: "l", reason: "X", members: ["s", "l"] },
    }));
    const ket = make();
    const Probe = () => (
      <p>{`${useFlagInt("n", 0)}/${useFlagInt("bad", 9)}/${useFlagEnum("size", "s")}`}</p>
    );
    render(
      <KetProvider client={ket}>
        <Probe />
      </KetProvider>,
    );
    await waitFor(() => expect(screen.getByText("4/9/l")).toBeTruthy());
  });

  test("useConfig (05 §9) reads a json flag's object, else the default", async () => {
    edge(() => ({ cfg: on({ limit: 3 }), bad: on("x") }));
    const ket = make();
    const Probe = () => (
      <p>{`${useConfig("cfg", { limit: 1 }).limit}/${useConfig("bad", { limit: 9 }).limit}`}</p>
    );
    render(
      <KetProvider client={ket}>
        <Probe />
      </KetProvider>,
    );
    await waitFor(() => expect(screen.getByText("3/9")).toBeTruthy());
  });

  test("hydration reads the bootstrap the server rendered from, not the client's own values", async () => {
    edge(() => ({ checkout: on(true) }));
    const ket = make({ bootstrap: { flags: { checkout: true } } });
    const Probe = () => <p>{String(useFlag("checkout"))}</p>;
    const el = document.createElement("div");
    el.innerHTML = "<p>false</p>"; // the server had no bootstrap
    document.body.append(el);
    const onRecoverableError = vi.fn();
    let root: ReturnType<typeof hydrateRoot> | undefined;
    await act(async () => {
      root = hydrateRoot(
        el,
        <KetProvider client={ket} options={{ host: "https://ket.test" }}>
          <Probe />
        </KetProvider>,
        { onRecoverableError },
      );
    });
    expect(onRecoverableError).not.toHaveBeenCalled();
    await waitFor(() => expect(el.textContent).toBe("true"));
    act(() => root?.unmount());
    el.remove();
  });
});

describe("<KetFeature>", () => {
  test("shows children when on, the fallback when off, and reacts to changes", async () => {
    let flags: Record<string, unknown> = { f: on(false, "off") };
    edge(() => flags);
    const ket = make();
    render(
      <KetProvider client={ket}>
        <KetFeature flag="f" fallback={<p>old</p>}>
          <p>new</p>
        </KetFeature>
      </KetProvider>,
    );
    await waitFor(() => expect(screen.getByText("old")).toBeTruthy());
    flags = { f: on(true, "on") };
    await act(async () => {
      await ket.flags.refresh();
    });
    expect(screen.getByText("new")).toBeTruthy();
  });

  test("variant matches the variant, not the value", async () => {
    edge(() => ({ exp: on("blue-button", "blue") }));
    const ket = make();
    render(
      <KetProvider client={ket}>
        <KetFeature flag="exp" variant="red" fallback={<p>not red</p>}>
          <p>red</p>
        </KetFeature>
        <KetFeature flag="exp" variant="blue">
          <p>blue</p>
        </KetFeature>
      </KetProvider>,
    );
    await waitFor(() => expect(screen.getByText("blue")).toBeTruthy());
    expect(screen.getByText("not red")).toBeTruthy();
    expect(screen.queryByText("red")).toBeNull();
  });
});

describe("<KetErrorBoundary>", () => {
  const Boom = () => {
    throw new Error("kaboom");
  };

  test("renders the fallback, calls onError and the SDK's captureException", () => {
    edge(() => ({}));
    const ket = make();
    const capture = vi.fn();
    ket.captureException = capture;
    const onError = vi.fn();
    const err = vi.spyOn(console, "error").mockImplementation(() => {});
    render(
      <KetProvider client={ket}>
        <KetErrorBoundary fallback={<p>broken</p>} onError={onError}>
          <Boom />
        </KetErrorBoundary>
      </KetProvider>,
    );
    err.mockRestore();
    expect(screen.getByText("broken")).toBeTruthy();
    expect(onError).toHaveBeenCalledWith(
      expect.objectContaining({ message: "kaboom" }),
      expect.anything(),
    );
    expect(capture).toHaveBeenCalledWith(
      expect.objectContaining({ message: "kaboom" }),
      expect.any(Object),
    );
  });

  test("a function fallback can reset the boundary", () => {
    let boom = true;
    const Maybe = () => {
      if (boom) throw new Error("x");
      return <p>fine</p>;
    };
    const err = vi.spyOn(console, "error").mockImplementation(() => {});
    render(
      <KetErrorBoundary
        fallback={(_e, reset) => (
          <button type="button" onClick={reset}>
            retry
          </button>
        )}
      >
        <Maybe />
      </KetErrorBoundary>,
    );
    boom = false;
    act(() => screen.getByText("retry").click());
    err.mockRestore();
    expect(screen.getByText("fine")).toBeTruthy();
  });
});

describe("server rendering", () => {
  test("renders bootstrapped flags without a window, a client or any request", () => {
    const f = edge(() => ({}));
    vi.stubGlobal("window", undefined);
    const Probe = () => {
      const s = useFlag("theme", "light");
      const on = useFlag("checkout");
      return <p>{`${s}/${on}`}</p>;
    };
    const html = renderToString(
      <KetProvider
        apiKey="ket_pk_ssr"
        options={{
          host: "https://ket.test",
          bootstrap: {
            flags: { theme: "dark", checkout: { key: "checkout", value: true, reason: "SPLIT" } },
          },
        }}
      >
        <Probe />
        <KetFeature flag="checkout">
          <i>feature</i>
        </KetFeature>
      </KetProvider>,
    );
    expect(html).toContain("dark/true");
    expect(html).toContain("feature");
    expect(f).not.toHaveBeenCalled();
  });

  test("a server flags.bootstrap() blob renders on the server and hydrates without a mismatch", async () => {
    const f = edge(() => ({
      checkout: on(true),
      size: { value: "l", variant: "l", reason: "SPLIT", enum: ["s", "l"] },
    }));
    const server = serverInit("ket_sk_react", { host: "https://ket.test" });
    const boot = JSON.parse(
      JSON.stringify(await server.flags.bootstrap({ user: { anonymousId: "anon_ssr" } })),
    );
    await server.shutdown(0);
    const options = { host: "https://ket.test", bootstrap: boot };
    const Probe = () => <p>{`${useFlag("checkout")}/${useFlagEnum("size", "s")}`}</p>;
    const w = window;
    vi.stubGlobal("window", undefined);
    const html = renderToString(
      <KetProvider apiKey="ket_pk_ssr" options={options}>
        <Probe />
      </KetProvider>,
    );
    vi.stubGlobal("window", w);
    expect(html).toContain("true/l");

    const ket = make({ bootstrap: boot });
    expect(ket.anonymousId).toBe("anon_ssr");
    const el = document.createElement("div");
    el.innerHTML = html;
    document.body.append(el);
    const onRecoverableError = vi.fn();
    let root: ReturnType<typeof hydrateRoot> | undefined;
    await act(async () => {
      root = hydrateRoot(
        el,
        <KetProvider client={ket} options={options}>
          <Probe />
        </KetProvider>,
        { onRecoverableError },
      );
    });
    expect(onRecoverableError).not.toHaveBeenCalled();
    expect(el.textContent).toBe("true/l");
    // The browser served the bootstrap: the only evaluate is the server's.
    const evals = f.mock.calls.filter(([u]) => new URL(String(u)).pathname === "/f/v1/evaluate");
    expect(evals).toHaveLength(1);
    act(() => root?.unmount());
    el.remove();
  });
});
