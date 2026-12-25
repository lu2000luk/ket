// #380 UI Kit area against the mocked API (the screenshot fixtures of e2e/shots.ui-kit.ts): the curve editor and
// motion math, the locale matrix (missing strings, placeholder checks, the AI wand through ui_kit.translate), the
// binding flow (bind with an A/B map, unbind), Save and the motion spec written to ui.json. Monaco is a textarea here.
import { fireEvent, render, screen as rtl, waitFor, within } from "@testing-library/react";
import type { ChangeEvent } from "react";
import { describe, expect, it, vi } from "vitest";
import { overlay } from "@/components/ui-kit/agent-tab";
import { CurveEditor } from "@/components/ui-kit/curve-editor";
import type { UiCodeEditorProps } from "@/components/ui-kit/editor-loader";
import type { OpInput } from "@/lib/api";
import { placeholderIssue, placeholders, worstCase } from "@/lib/ui-kit";
import { motionValid, parseBezier, springEasing } from "@/lib/ui-kit-motion";
import { mockApi, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";
import { ME } from "../../e2e/shots.manifest";
import { AGENT_EVENTS, AGENT_RUN, UI_KIT_AGENT_OPS, UI_KIT_OPS } from "../../e2e/shots.ui-kit";

vi.mock("@/components/ui-kit/code-editor", () => ({
  default: (p: UiCodeEditorProps) => (
    <textarea
      aria-label={p.label}
      value={p.value}
      readOnly={p.readOnly}
      onChange={(e: ChangeEvent<HTMLTextAreaElement>) => p.onChange?.(e.target.value)}
    />
  ),
}));

const ITEM = "/acme/app/production/ui-kit/uik_banner";

function api(extra: Record<string, (i: OpInput) => unknown> = {}) {
  const ops = Object.fromEntries(
    Object.entries({ ...UI_KIT_OPS, ...extra }).map(([k, v]) => [
      k,
      (i: OpInput) => (typeof v === "function" ? v(i) : structuredClone(v)),
    ]),
  );
  return mockApi({ requests: signedIn(ME as never), ops });
}
const calls = (a: ReturnType<typeof api>, name: string) =>
  a.calls.filter((c) => c.name === name).map((c) => c.input as Record<string, unknown>);

describe("motion math", () => {
  it("parses named and cubic-bezier easings and settles springs at 1", () => {
    expect(parseBezier("ease-out")).toEqual([0, 0, 0.58, 1]);
    expect(parseBezier("cubic-bezier(.2,.8,.2,1)")).toEqual([0.2, 0.8, 0.2, 1]);
    expect(parseBezier("steps(4)")).toBeNull();
    const [easing, ms] = springEasing({ stiffness: 170, damping: 26, mass: 1 });
    expect(easing).toMatch(/^linear\(0,.*,1\)$/);
    expect(ms).toBeGreaterThan(100);
    expect(ms).toBeLessThanOrEqual(3000);
    expect(motionValid({ preset: "slide", duration: 240 })).toBe(true);
    expect(motionValid({ duration: 6000 })).toBe(false);
    expect(motionValid({ spring: { stiffness: 0, damping: 10, mass: 1 } })).toBe(false);
  });
});

describe("curve editor", () => {
  it("moves a control point by keyboard and switches to a spring", () => {
    const onChange = vi.fn();
    render(<CurveEditor value={{ preset: "slide" }} onChange={onChange} />);
    const h1 = rtl.getByRole("slider", { name: "First control point" });
    fireEvent.keyDown(h1, { key: "ArrowRight" });
    expect(onChange).toHaveBeenLastCalledWith({
      preset: "slide",
      easing: "cubic-bezier(0.21,0.8,0.2,1)",
    });
    fireEvent.keyDown(h1, { key: "ArrowUp", shiftKey: true });
    expect(onChange.mock.lastCall?.[0].easing).toBe("cubic-bezier(0.2,0.9,0.2,1)");
    fireEvent.click(rtl.getByRole("button", { name: "Spring" }));
    expect(onChange).toHaveBeenLastCalledWith({
      preset: "slide",
      easing: undefined,
      duration: undefined,
      spring: { stiffness: 170, damping: 26, mass: 1 },
    });
  });

  it("shows the spring's settle time and its sliders", () => {
    render(
      <CurveEditor
        value={{ preset: "sheet", spring: { stiffness: 300, damping: 30, mass: 1 } }}
        onChange={() => {}}
      />,
    );
    expect(rtl.getByTestId("easing").textContent).toMatch(/^Settles in \d+ ms$/);
    for (const k of ["Stiffness", "Damping", "Mass"]) expect(rtl.getByText(k)).toBeTruthy();
  });
});

describe("placeholders and worst case", () => {
  it("keeps ICU arguments, plural keys and printf tokens", () => {
    expect(placeholders("Hi {name}, {count, plural, one {# item} other {# items}} %s")).toEqual([
      "%s",
      "count:one",
      "count:other",
      "{count,plural}",
      "{name}",
    ]);
    expect(placeholders("broken {name")).toBeNull();
    expect(placeholderIssue("Hi {name}", "Hallo {name}")).toBeNull();
    expect(placeholderIssue("Hi {name}", "Hallo {nom}")).toBe("differ");
    expect(placeholderIssue("Hi {name}", "Hallo {name")).toBe("unbalanced");
  });

  it("stretches strings and lists but keeps ids and URLs", () => {
    const out = worstCase({ id: "q1", title: "Hi", url: "https://x.y", items: [1] }) as Record<
      string,
      unknown
    >;
    expect(out.id).toBe("q1");
    expect(out.url).toBe("https://x.y");
    expect((out.items as number[]).length).toBe(12);
    expect(out.title).not.toBe("Hi");
  });
});

describe("locale matrix", () => {
  it("flags missing strings and broken placeholders, and fills a locale with the AI wand for review", async () => {
    const a = api({
      "ui_kit.translate": (i) => ({
        locale: i.locale,
        source_locale: "en",
        translations: {
          body: "Wir nutzen Cookies.",
          greeting: "Hallo {name}, {count, plural, one {# Wahl} other {# Wahlen}}",
        },
        rejected: [],
        cost_micros: 120,
      }),
    });
    const { screen, user } = renderRoute(`${ITEM}?tab=locales`, { api: a });
    expect((await screen.findByTestId("missing-de")).textContent).toBe("2 missing");
    // ar keeps {name} but drops the plural
    expect(
      screen.getAllByLabelText("Placeholders differ from the default locale").length,
    ).toBeGreaterThan(0);

    await user.click(
      screen.getByRole("button", { name: "Translate the missing de strings with AI" }),
    );
    await user.click(await screen.findByRole("button", { name: "Generate" }));
    await waitFor(() => expect(calls(a, "ui_kit.translate")).toHaveLength(1));
    const req = calls(a, "ui_kit.translate")[0];
    expect(req).toMatchObject({
      env_id: "env_production",
      item: "ui/consent_banner/calm",
      locale: "de",
      source_locale: "en",
    });
    expect(req.keys).toEqual(["body", "greeting"]);

    const cell = await screen.findByRole("textbox", { name: "body in de" });
    expect((cell as HTMLInputElement).value).toBe("Wir nutzen Cookies.");
    expect(cell.closest("[data-draft]")).not.toBeNull();
    expect(screen.queryByTestId("missing-de")).toBeNull();
    // nothing is saved until Save
    expect(calls(a, "ui_kit.update_files")).toHaveLength(0);
  });
});

describe("binding flow", () => {
  it("binds the item to its slot with an experiment's variants mapped, and unbinds a slot", async () => {
    const a = api({
      "ui_kit.bind": (i) => ({
        env_id: i.env_id,
        slot: i.slot,
        item_id: "uik_banner",
        variants: i.variants,
      }),
      "ui_kit.unbind": (i) => ({ env_id: i.env_id, slot: i.slot }),
    });
    const { screen, user } = renderRoute(ITEM, { api: a });
    await user.click(await screen.findByRole("button", { name: "Bind" }));
    const dlg = within(await screen.findByRole("dialog"));
    await user.click(dlg.getByRole("button", { name: "Add A/B test" }));
    await user.type(dlg.getByRole("textbox", { name: "Experiment id" }), "exp_01jq0banner");
    await user.click(dlg.getByRole("button", { name: "Bind" }));
    await waitFor(() => expect(calls(a, "ui_kit.bind")).toHaveLength(1));
    expect(calls(a, "ui_kit.bind")[0]).toEqual({
      env_id: "env_production",
      item: "uik_banner",
      slot: "consent_banner",
      variants: { experiment: "exp_01jq0banner", map: { control: null, compact: "compact" } },
    });

    await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull());
    await user.click((await screen.findAllByRole("button", { name: "Bind" }))[0]);
    const again = within(await screen.findByRole("dialog"));
    await user.click(again.getByRole("button", { name: "Unbind consent_banner" }));
    await waitFor(() =>
      expect(calls(a, "ui_kit.unbind")).toEqual([
        { env_id: "env_production", slot: "consent_banner" },
      ]),
    );
  });
});

describe("bindings page", () => {
  it("names a per-survey slot by its survey, not its id", async () => {
    const { screen } = renderRoute("/acme/app/production/ui-kit/bindings", { api: api() });
    expect(await screen.findByText("Surveys: Post-checkout NPS")).toBeTruthy();
    expect(screen.queryByText("Surveys: srv_01jq0nps")).toBeNull();
  });
});

describe("editor", () => {
  it("saves the working set as a commit on the branch with the loaded parent", async () => {
    const a = api({
      "ui_kit.update_files": () => ({
        branch: "main",
        commit: { sha: "f".repeat(40) },
        deploy_request_id: null,
      }),
    });
    const { screen, user } = renderRoute(ITEM, { api: a });
    const src = await screen.findByRole("textbox", { name: "Source of index.tsx" });
    fireEvent.change(src, { target: { value: "export default () => null\n" } });
    expect(await screen.findByText("1 unsaved")).toBeTruthy();
    await user.click(screen.getByRole("button", { name: "Save" }));
    await waitFor(() => expect(calls(a, "ui_kit.update_files")).toHaveLength(1));
    expect(calls(a, "ui_kit.update_files")[0]).toMatchObject({
      project_id: "prj_app",
      item: "ui/consent_banner/calm",
      branch: "main",
      parent: "9c1d2e3f4a5b6c7d8e9f0a1b2c3d4e5f6a7b8c9d",
      files: [{ path: "index.tsx", content: "export default () => null\n" }],
    });
    // the preview compiles the unsaved change
    await waitFor(
      () =>
        expect(
          calls(a, "ui_kit.compile").some((c) => (c.files as unknown[] | undefined)?.length === 1),
        ).toBe(true),
      { timeout: 3000 },
    );
  });

  it("says a pull request was opened instead of saved, and keeps the edit", async () => {
    const pull_request = { number: 7, url: "https://forge.example/pr/7", target_branch: "main" };
    const a = api({
      "ui_kit.update_files": () => ({ branch: "main", item: null, forge: { pull_request } }),
    });
    const { screen, user } = renderRoute(ITEM, { api: a });
    const src = await screen.findByRole("textbox", { name: "Source of index.tsx" });
    fireEvent.change(src, { target: { value: "export default () => null\n" } });
    await screen.findByText("1 unsaved");
    await user.click(screen.getByRole("button", { name: "Save" }));
    expect(await screen.findByText(/pull request.*7|7.*pull request/i)).toBeTruthy();
    expect(screen.queryByText(/^Saved/)).toBeNull();
    expect(screen.getByText("1 unsaved")).toBeTruthy();
  });
});

// #379 (19 §12): the editor's Agent side. The item goes out as a `ui_kit` workspace; a pending screenshot card is
// answered by the editor itself (it compiles the agent's draft over the buffer for an off-screen preview); a
// workspace_propose card shows the summary, the check line, the agent's screenshots and the diff, and Accept puts
// the files into the editor.
describe("agent", () => {
  const SIDE = { "ket.uikit.side": "agent" };
  const RUN_KEY = "ket:agent:helper:env_production:ui:uik_banner";
  const withStorage = (entries: Record<string, string>) => {
    for (const [k, v] of Object.entries(entries)) localStorage.setItem(k, v);
    return () => {
      for (const k of Object.keys(entries)) localStorage.removeItem(k);
    };
  };

  it("sends the item as a ui_kit workspace with the editor's problems", async () => {
    const done = withStorage(SIDE);
    const a = api({ ...UI_KIT_AGENT_OPS, "agent.runs_create": () => AGENT_RUN });
    const { screen, user } = renderRoute(ITEM, { api: a });
    expect(await screen.findByText("Edit with agent", {}, { timeout: 5000 })).toBeTruthy();
    await user.type(screen.getByRole("textbox", { name: "Message the agent" }), "calmer please");
    await user.click(screen.getByRole("button", { name: "Send" }));
    await waitFor(() => expect(calls(a, "agent.runs_create")).toHaveLength(1));
    const ws = calls(a, "agent.runs_create")[0].workspace as Record<string, unknown>;
    expect(ws).toMatchObject({
      kind: "ui_kit",
      project_id: "prj_app",
      item: "uik_banner",
      path: "ui/consent_banner/calm",
      ui_kind: "consent_banner",
      branch: "main",
      entry: "index.tsx",
      preview: true,
    });
    expect((ws.files as Record<string, string>)["index.tsx"]).toContain("max-w-sm");
    expect(ws.problems).toEqual([
      "index.tsx:9 This button's text comes from a string that is empty in ar",
    ]);
    done();
  });

  it("answers a screenshot card by compiling the agent's draft over the buffer", async () => {
    const done = withStorage({ ...SIDE, [RUN_KEY]: "agr_ui" });
    // the run stops on the first screenshot card, not answered yet
    const upTo = AGENT_EVENTS.findIndex((e) => e.type === "proposal.resolved");
    const events = [
      ...AGENT_EVENTS.slice(0, upTo),
      { ...AGENT_EVENTS[upTo], type: "run.status", payload: { status: "awaiting_approval" } },
    ];
    const run = { ...AGENT_RUN, last_seq: events.length };
    const a = api({
      ...UI_KIT_AGENT_OPS,
      "agent.events_list": (i: OpInput) => ({
        run,
        events: events.filter((e) => e.seq > Number(i.after_seq ?? 0)),
        last_seq: events.length,
      }),
      "agent.proposals_decide": () => run,
    });
    renderRoute(ITEM, { api: a });
    await waitFor(
      () =>
        expect(
          calls(a, "ui_kit.compile").some(
            (c) =>
              c.inline === true &&
              (c.files as { path: string; content?: string }[] | undefined)?.some(
                (f) => f.path === "index.tsx" && f.content?.includes("max-w-xl"),
              ),
          ),
        ).toBe(true),
      { timeout: 5000 },
    );
    done();
  });

  it("shows the change with its screenshots and accepts the files into the editor", async () => {
    const done = withStorage({ ...SIDE, [RUN_KEY]: "agr_ui" });
    const a = api({ ...UI_KIT_AGENT_OPS, "agent.proposals_decide": () => AGENT_RUN });
    const { screen, user } = renderRoute(ITEM, { api: a });
    expect(
      await screen.findByText(
        "Wider rounded card, labelled dialog, 40 px buttons",
        {},
        { timeout: 5000 },
      ),
    ).toBeTruthy();
    expect(screen.getByText("Compiles; no accessibility failures in light or dark")).toBeTruthy();
    expect(screen.getByRole("img", { name: "Agent screenshot 1" })).toBeTruthy();
    expect(screen.getByRole("img", { name: "Agent screenshot 2" })).toBeTruthy();
    await user.click(screen.getByRole("button", { name: /Show changes/ }));
    expect(await screen.findByText(/max-w-xl/)).toBeTruthy();
    await user.click(screen.getByRole("button", { name: "Accept into editor" }));
    await waitFor(() =>
      expect(calls(a, "agent.proposals_decide")[0]).toMatchObject({
        proposal_id: "wsp_w1",
        decision: "approve",
      }),
    );
    await waitFor(() =>
      expect(
        (screen.getByRole("textbox", { name: "Source of index.tsx" }) as HTMLTextAreaElement).value,
      ).toContain("max-w-xl"),
    );
    done();
  });

  it("overlays a draft on the buffer", () => {
    expect(overlay({ a: "1", b: "2" }, { files: { b: "3", c: "4" }, delete: ["a", 5] })).toEqual({
      b: "3",
      c: "4",
    });
  });
});
