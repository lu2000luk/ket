// biome-ignore-all lint/correctness/noComponentHookFactories: the test probe sits next to the test that uses it
// The client provider: a server render of the bootstrap blob, then hydration in happy-dom.
import { useFlag } from "@ket/react";
import { act } from "@testing-library/react";
import { hydrateRoot } from "react-dom/client";
import { renderToString } from "react-dom/server";
import { afterEach, describe, expect, test, vi } from "vitest";
import { KetNextProvider } from "../src/client.tsx";
import { ANON_COOKIE, getBootstrap } from "../src/index.ts";
import { fetchMock, server, shutdownAll } from "./fixtures.ts";

afterEach(shutdownAll);

describe("KetNextProvider", () => {
  test("renders the server's bootstrap and hydrates with the same values", async () => {
    fetchMock();
    const k = server();
    // the anonymous id comes from the middleware's cookie; the browser adopts it, so the hashes match
    const cookies = { get: (n: string) => (n === ANON_COOKIE ? { value: "anon_h" } : undefined) };
    const boot = JSON.parse(JSON.stringify(await getBootstrap(k, { cookies })));
    const options = {
      host: "https://ket.test",
      persistence: "memory" as const,
      autocapture: false,
    };
    const Probe = () => <p>{useFlag("theme", "none")}</p>;
    const tree = (
      <KetNextProvider apiKey="ket_pk_next" options={options} bootstrap={boot}>
        <Probe />
      </KetNextProvider>
    );
    const w = window;
    vi.stubGlobal("window", undefined);
    const html = renderToString(tree);
    vi.stubGlobal("window", w);
    expect(html).toContain("B");

    const el = document.createElement("div");
    el.innerHTML = html;
    document.body.append(el);
    const onRecoverableError = vi.fn();
    let root: ReturnType<typeof hydrateRoot> | undefined;
    await act(async () => {
      root = hydrateRoot(el, tree, { onRecoverableError });
    });
    expect(onRecoverableError).not.toHaveBeenCalled();
    expect(el.textContent).toBe("B");
    act(() => root?.unmount());
    el.remove();
  });
});
