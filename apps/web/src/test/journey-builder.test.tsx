// The journey builder (05 §11.9, #215): the pure graph edits (add, wire, remove, copy/paste, tidy, undo) and the
// list and builder pages against a mocked API (autosave through journeys.update_draft with expected_rev).
import { configure, waitFor } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import type { OpName } from "@/lib/api";
import {
  addNode,
  commit,
  connect,
  copyNodes,
  edgesOf,
  emptyGraph,
  history,
  issuePort,
  issuesByNode,
  pasteNodes,
  portsOf,
  redo,
  removeNodes,
  TRIGGER,
  tidy,
  undo,
} from "@/lib/journeys";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

configure({ asyncUtilTimeout: 5000 });

describe("journey graph edits", () => {
  it("adds, wires, copies and removes nodes", () => {
    const a = addNode(emptyGraph(), "wait", { x: 300.4, y: 10 });
    expect(a.id).toBe("n1");
    expect(a.graph.start).toBe("n1");
    expect(a.graph.nodes.n1.canvas).toEqual({ x: 300, y: 10 });

    const b = addNode(a.graph, "branch", { x: 600, y: 0 }, undefined, { node: "n1", port: "next" });
    expect(b.graph.nodes.n1.next).toBe("n2");
    expect(portsOf(b.graph.nodes.n2).map((p) => p.id)).toEqual(["cases.0", "else"]);

    const c = addNode(b.graph, "exit", { x: 900, y: 0 }, undefined, {
      node: "n2",
      port: "cases.0",
    });
    let g = connect(c.graph, "n2", "else", "n3");
    expect(connect(g, "n3", "next", "n3")).toBe(g);
    expect(edgesOf(g).map((e) => e.id)).toEqual([
      `${TRIGGER}:start`,
      "n1:next",
      "n2:cases.0",
      "n2:else",
    ]);

    const pasted = pasteNodes(g, copyNodes(g, ["n2", "n3"]), { x: 40, y: 40 });
    expect(pasted.ids).toEqual(["n4", "n5"]);
    expect(pasted.graph.nodes.n4.cases).toEqual([{ if: "", next: "n5" }]);
    expect(pasted.graph.nodes.n4.canvas).toEqual({ x: 640, y: 40 });

    g = removeNodes(pasted.graph, ["n3", TRIGGER]);
    expect(g.nodes.n3).toBeUndefined();
    expect(g.nodes.n2.else).toBeNull();
    expect((g.nodes.n2.cases as { next: string | null }[])[0].next).toBeNull();
    expect(removeNodes(g, ["n1"]).start).toBeNull();
  });

  it("tidies every card left to right and undoes it in one step", () => {
    const a = addNode(emptyGraph(), "wait", { x: 0, y: 500 });
    const b = addNode(a.graph, "exit", { x: -900, y: 0 }, undefined, { node: "n1", port: "next" });
    const tidied = tidy(b.graph);
    const t = tidied.canvas?.trigger?.x ?? 0;
    const x1 = tidied.nodes.n1.canvas?.x ?? 0;
    const x2 = tidied.nodes.n2.canvas?.x ?? 0;
    expect(t).toBeLessThan(x1);
    expect(x1).toBeLessThan(x2);

    let h = commit(history(b.graph), tidied);
    expect(h.present).toBe(tidied);
    h = undo(h);
    expect(h.present).toBe(b.graph);
    expect(redo(h).present).toBe(tidied);
    // a live drag replaces the present without an undo step
    expect(commit(h, tidied, false).past).toHaveLength(0);
  });

  it("maps validation issues onto nodes and ports", () => {
    const by = issuesByNode([
      { node: null, field: "start", message: "no start" },
      { node: "n2", field: "cases.0.if", message: "bad KEX" },
    ]);
    expect(by.get(TRIGGER)?.[0].message).toBe("no start");
    expect(issuePort(null, "start")).toBe("start");
    expect(
      issuePort({ type: "branch", cases: [{ if: "", next: null }], else: null }, "cases.0.if"),
    ).toBe("cases.0");
  });
});

const member = me({
  orgs: [
    org(
      "acme",
      [project("app", [env("production", "production")], ["messaging:read", "messaging:write"])],
      "owner",
    ),
  ],
});
const apiWith = (ops: Partial<Record<OpName, (i: Record<string, unknown>) => unknown>>) =>
  mockApi({ requests: signedIn(member), ops });

const journey = (over: Record<string, unknown> = {}) => ({
  id: "jrn_1",
  env_id: "env_production",
  key: "welcome",
  name: "Welcome",
  description: null,
  kind: "triggered",
  status: "draft",
  live_version: null,
  draft_rev: 3,
  draft: {
    ...emptyGraph(),
    trigger: { type: "event", event: "signed_up" },
    start: "n1",
    nodes: {
      n1: { type: "wait", duration_ms: 86_400_000, next: "n2", canvas: { x: 320, y: 0 } },
      n2: { type: "exit", canvas: { x: 640, y: 0 } },
    },
  },
  created_at: "2026-12-01T00:00:00Z",
  updated_at: "2026-12-01T00:00:00Z",
  ...over,
});

const builderOps = (
  extra: Partial<Record<OpName, (i: Record<string, unknown>) => unknown>> = {},
) => ({
  "journeys.get": () => journey(),
  "journeys.node_types": () => ({
    node_types: [
      { type: "wait", name: "Wait" },
      { type: "exit", name: "Exit" },
    ],
  }),
  "journeys.validate": () => ({ valid: true, errors: [], warnings: [] }),
  ...extra,
});

describe("/messaging/journeys", () => {
  it("lists journeys without broadcasts", async () => {
    const api = apiWith({
      "journeys.list": () => ({
        journeys: [journey(), journey({ id: "jrn_2", name: "Black Friday", kind: "broadcast" })],
        next: null,
      }),
    });
    const r = renderRoute("/acme/app/production/messaging/journeys", { api });
    expect(await r.findByText("Welcome")).toBeTruthy();
    expect(r.queryByText("Black Friday")).toBeNull();
  });

  it("draws the draft and autosaves a keyboard delete with expected_rev", async () => {
    const api = apiWith(
      builderOps({
        "journeys.update_draft": (i) => journey({ draft: i.draft, draft_rev: 4 }),
      }),
    );
    const r = renderRoute("/acme/app/production/messaging/journeys/jrn_1", { api });
    const canvas = await r.findByRole("application", { name: /canvas/i });
    await waitFor(() => expect(r.container.querySelector('[data-node="n2"]')).toBeTruthy());

    // select everything and delete it from the keyboard (the trigger card stays)
    canvas.focus();
    await r.user.keyboard("{Control>}a{/Control}{Delete}");
    await waitFor(
      () => {
        const save = api.calls.find((c) => c.name === "journeys.update_draft");
        expect(save?.input).toMatchObject({ id: "jrn_1", expected_rev: 3 });
        if (!save) throw new Error("no journeys.update_draft call yet");
        const { draft } = save.input as {
          draft: { start: string | null; nodes: Record<string, unknown> };
        };
        expect(draft.nodes).toEqual({});
        expect(draft.start).toBeNull();
      },
      { timeout: 4000 },
    );
  });
});
