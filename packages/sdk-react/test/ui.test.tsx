// <KetUi> and useKetUi (19 §7.5): a slot renders its custom UI in place, here a `runtime: "react"` item that mounts
// with its own root (its own React), updates with new props and falls back to the built-in UI.
import { init, type Ket, type UiModule } from "@ket/js";
import { act, cleanup, render, screen, waitFor } from "@testing-library/react";
import { createElement } from "react";
import { createRoot } from "react-dom/client";
import { afterEach, describe, expect, test, vi } from "vitest";
import { KetProvider, KetUi, useKetUi } from "../src/index.tsx";

const clients: Ket[] = [];
afterEach(async () => {
  cleanup();
  for (const k of clients.splice(0)) await k.shutdown().catch(() => {});
  vi.unstubAllGlobals();
});

const Item = ({ title, actions }: { title: string; actions: { dismiss(): void } }) =>
  createElement("button", { type: "button", onClick: () => actions.dismiss() }, title);

// a compiled react item's entry: its own React root inside the slot element
const mod: UiModule = {
  default: Item,
  __ket_mount: (ui, o) => {
    const host = document.createElement("div");
    host.setAttribute("data-item", "");
    (o.target as Element).append(host);
    const root = createRoot(host);
    const el = (p: Record<string, unknown>) =>
      createElement(ui as typeof Item, {
        ...(p as { title: string }),
        actions: o.actions as never,
      });
    root.render(el(o.props as Record<string, unknown>));
    return {
      update: (p) => root.render(el(p)),
      unmount: async () => {
        root.unmount();
        host.remove();
      },
    };
  },
};

let seen: unknown = "unset";
const Probe = () => {
  seen = useKetUi("in_app:promo").descriptor?.id ?? null;
  return null;
};

function client() {
  vi.stubGlobal(
    "fetch",
    vi.fn(async (url: string | URL) => {
      const path = new URL(String(url)).pathname;
      const body =
        path === "/f/v1/evaluate"
          ? {
              version: 1,
              flags: {},
              ui: {
                "in_app:promo": {
                  id: "uik_1",
                  kind: "in_app",
                  v: "uiv_1",
                  rt: "react@19.3.1",
                  js: "e.js",
                  sri: { js: "sha384-e" },
                  pre: [["e.js", "sha384-e"]],
                  sandbox: "shadow",
                  prefetch: "idle",
                  props: "static",
                },
              },
            }
          : { accepted: 1 };
      return new Response(JSON.stringify(body), {
        headers: { "content-type": "application/json" },
      });
    }),
  );
  const k = init(`ket_pk_ui${clients.length}`, {
    host: "https://ket.test",
    persistence: "memory",
    consent: "granted",
    autocapture: false,
    crashes: false,
    flushIntervalMs: 3_600_000,
    ui: { importer: async () => mod, preload: async () => {} },
  });
  clients.push(k);
  return k;
}

describe("<KetUi>", () => {
  test("mounts a react item with its own root, updates its props, closes on dismiss", async () => {
    const ket = client();
    const dismiss = vi.fn();
    const view = render(
      <KetProvider client={ket}>
        <KetUi
          slot="in_app:promo"
          props={{ title: "Hi" }}
          actions={{ dismiss }}
          fallback={<p>built-in</p>}
        />
      </KetProvider>,
    );
    await waitFor(() => expect(screen.getByRole("button").textContent).toBe("Hi"));
    expect(document.querySelector("[data-ket-slot='in_app:promo'] [data-item]")).toBeTruthy();
    view.rerender(
      <KetProvider client={ket}>
        <KetUi
          slot="in_app:promo"
          props={{ title: "Bye" }}
          actions={{ dismiss }}
          fallback={<p>built-in</p>}
        />
      </KetProvider>,
    );
    await waitFor(() => expect(screen.getByRole("button").textContent).toBe("Bye"));
    act(() => screen.getByRole("button").click());
    await waitFor(() => expect(document.querySelector("[data-item]")).toBeNull());
    expect(dismiss).toHaveBeenCalled();
    expect(screen.queryByText("built-in")).toBeNull();
  });

  test("an unbound slot renders the fallback; useKetUi reads the descriptor", async () => {
    const ket = client();
    render(
      <KetProvider client={ket}>
        <Probe />
        <KetUi slot="crash_dialog" fallback={<p>built-in</p>} />
      </KetProvider>,
    );
    await waitFor(() => expect(screen.getByText("built-in")).toBeTruthy());
    await waitFor(() => expect(seen).toBe("uik_1"));
  });
});
