// Every route of the screenshot manifest (e2e/shots.manifest.ts) rendered with its mocked data, with the dialog
// a shot opens: the route error boundary must never show. Catches render crashes such as a Base UI part outside its
// root ("FieldRootContext is missing"). A static scan also fails on a Field part written outside a <Field>.
// SMOKE=<substring> narrows the render test to matching routes while debugging.
import { readdirSync, readFileSync, statSync } from "node:fs";
import { join } from "node:path";
import { waitFor, within } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import { ApiError, type OpInput, type OpName } from "@/lib/api";
import { t } from "@/lib/i18n";
import type { Me } from "@/lib/session";
import { mockApi, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";
import { ME, SHOTS } from "../../e2e/shots.manifest";

const only = process.env.SMOKE;
// one render per route and dialog: the manifest lists many visual states of the same route
const key = (s: (typeof SHOTS)[number]) => `${s.route}${s.click ? ` → ${s.click}` : ""}`;
const shots = [...new Map(SHOTS.map((s) => [key(s), s])).values()].filter(
  (s) => !only || s.route.includes(only),
);

describe("every manifest route renders without the error boundary", () => {
  it.each(shots.map((s) => [key(s), s] as const))("%s", async (_key, shot) => {
    const ops = Object.fromEntries(
      Object.entries(shot.ops ?? {}).map(([name, f]) => [
        name,
        async (i: OpInput) => {
          try {
            return typeof f === "function" ? await f(i) : structuredClone(f);
          } catch (e) {
            // @ket/api's mockError, as the browser client would surface it
            const m = e as { status?: number; code?: string; message: string; details?: never };
            throw m.status ? new ApiError(m.status, m.code ?? "error", m.message, m.details) : e;
          }
        },
      ]),
    ) as Partial<Record<OpName, (i: OpInput) => unknown>>;
    const base = signedIn((shot.me ?? ME) as Me);
    const requests = {
      ...base,
      "GET /instance": () => ({ ...base["GET /instance"](), ...shot.instance }),
      // `me: null` is a signed-out visitor (login pages), as the screenshot harness answers it
      ...(shot.me === null
        ? {
            "GET /me": () => {
              throw new ApiError(401, "unauthenticated", "Sign in");
            },
          }
        : {}),
      ...Object.fromEntries(Object.entries(shot.requests ?? {}).map(([k, v]) => [k, () => v])),
    };
    for (const [k, v] of Object.entries(shot.storage ?? {})) localStorage.setItem(k, v);
    const { screen, user } = renderRoute(shot.route, { api: mockApi({ ops, requests }) });
    const crashed = () =>
      screen.queryByText(t("state.copy_details"))?.closest("[role=alert]") ?? null;
    // the page's h1, or the text the shot waits for (pages without an h1; SSE-fed text may never come here)
    const ready = () =>
      screen.queryAllByRole("heading", { level: 1 }).length > 0 ||
      (!!shot.waitFor && screen.queryAllByText(shot.waitFor).length > 0);
    await waitFor(() => expect(!!crashed() || ready()).toBe(true));
    // let the mocked queries settle so data-dependent parts render too
    await new Promise((r) => setTimeout(r, 50));
    if (shot.click && !crashed()) {
      await user.click((await screen.findAllByRole("button", { name: shot.click }))[0]);
      if (shot.item) await user.click(await screen.findByRole("menuitem", { name: shot.item }));
      await waitFor(() => expect(!!crashed() || !!screen.queryByRole("dialog")).toBe(true));
      for (const step of shot.steps ?? []) {
        const dlg = within(screen.getByRole("dialog"));
        if ("fill" in step)
          await user.type(dlg.getByRole("textbox", { name: step.fill }), step.value);
        else await user.click(dlg.getAllByRole(step.role ?? "button", { name: step.click })[0]);
      }
    }
    expect(crashed()?.textContent ?? null).toBeNull();
  });
});

// Base UI's Field.Label/Description/Error/Item/Validity throw outside a Field.Root
it("uses Field parts only inside a <Field>", () => {
  const src = join(import.meta.dirname, "..");
  const walk = (d: string): string[] =>
    readdirSync(d).flatMap((f) => {
      const p = join(d, f);
      return statSync(p).isDirectory() ? walk(p) : p.endsWith(".tsx") ? [p] : [];
    });
  const bad: string[] = [];
  for (const file of walk(src)) {
    if (file.endsWith(join("ui", "field.tsx"))) continue;
    const s = readFileSync(file, "utf8");
    const tag =
      /<(\/?)(Field|FieldLabel|FieldDescription|FieldError|FieldItem|FieldValidity)\b[^>]*?(\/?)>/g;
    let depth = 0;
    for (const m of s.matchAll(tag)) {
      const [, close, name, self] = m;
      if (name === "Field") depth += self ? 0 : close ? -1 : 1;
      else if (!close && depth <= 0)
        bad.push(`${file}:${s.slice(0, m.index).split("\n").length} ${name}`);
    }
  }
  expect(bad).toEqual([]);
});
