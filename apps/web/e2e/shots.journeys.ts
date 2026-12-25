// Screenshot fixtures of the journey builder (05 §11.9, #215): the list, the canvas with live stats, a validation
// error and an open port, the node settings sheet, the palette, and a custom script node. Light and dark at 1280
// and 768 px.
import { TRIGGER } from "../src/lib/journeys";
import type { Shot } from "./shots.manifest";

const ago = (min: number) => new Date(Date.now() - min * 60_000).toISOString();
const W = [1280, 768];
const P = "/acme/app/production";
const ENV = "env_production";

const draft = {
  schema: 1,
  trigger: { type: "event", event: "signup_completed" },
  entry: { reentry: "never", audience: 'user.plan == "free"' },
  exit_on: [{ event: "subscription_started" }],
  goal: { event: "subscription_started", within_ms: 1_209_600_000, exit: true },
  start: "n1",
  canvas: { trigger: { x: 0, y: 120 } },
  nodes: {
    n1: {
      type: "send",
      channel: "email",
      template: "welcome",
      next: "n2",
      canvas: { x: 320, y: 120 },
    },
    n2: { type: "wait", duration_ms: 172_800_000, next: "n3", canvas: { x: 640, y: 120 } },
    n3: {
      type: "branch",
      cases: [
        { if: "user.onboarding_completed == true", next: "n4" },
        { if: "count(event('project_created'), 7d) >= 3", next: "n6" },
      ],
      else: "n5",
      canvas: { x: 960, y: 96 },
    },
    n4: { type: "exit", canvas: { x: 1280, y: 0 } },
    n5: {
      type: "custom",
      node: "lead-score",
      settings: { threshold: 70, model: "{{ user.plan }}" },
      ports: { hot: "n6", cold: null },
      canvas: { x: 1280, y: 220 },
    },
    n6: {
      type: "send",
      channel: "email",
      template: "",
      next: null,
      canvas: { x: 1600, y: 140 },
    },
  },
};

const journey = (over: Record<string, unknown> = {}) => ({
  id: "jrn_onb",
  env_id: ENV,
  key: "onboarding",
  name: "Onboarding for free-plan signups",
  description: null,
  kind: "triggered",
  status: "live",
  live_version: 4,
  draft,
  draft_rev: 12,
  created_at: ago(60 * 24 * 30),
  updated_at: ago(42),
  ...over,
});

const nodeTypes = {
  node_types: [
    { type: "wait", name: "Wait", outputs: ["next"] },
    { type: "wait_until", name: "Wait until", outputs: ["next", "timeout_next"] },
    { type: "branch", name: "Branch", outputs: ["cases", "else"] },
    { type: "split", name: "Split", outputs: ["arms"] },
    { type: "send", name: "Send message", outputs: ["next"] },
    { type: "in_app", name: "In-app message", outputs: ["next"] },
    { type: "action", name: "Action", outputs: ["next"] },
    { type: "grant_offer", name: "Grant offer", outputs: ["next"] },
    { type: "exit", name: "Exit", outputs: [] },
    {
      type: "custom",
      custom: true,
      node: "lead-score",
      name: "Lead score",
      icon: "gauge",
      description: "Scores the user with the CRM model",
      outputs: ["hot", "cold"],
      input: {
        type: "object",
        properties: {
          threshold: { type: "integer", title: "Threshold", default: 50 },
          model: { type: "string", title: "Model" },
        },
        required: ["model"],
      },
      output: { type: "object", properties: { score: { type: "number" } } },
      execution: "sync",
      script: "crm-scoring",
    },
  ],
};

const stats = {
  nodes: {
    n1: { entered: 18_420, sends: { sent: 18_204, failed: 216 }, ports: { next: 18_204 } },
    n2: { entered: 18_204, waiting: 2_310, ports: { next: 15_894 } },
    n3: { entered: 15_894, ports: { case_0: 6_120, case_1: 1_904, else: 7_870 } },
    n4: { entered: 6_120 },
    n5: { entered: 7_870, errors: 12, ports: { hot: 2_402, cold: 5_456 } },
    n6: { entered: 4_306 },
  },
  totals: { enrolled: 18_420, goal_reached: 3_112 },
};

const validation = {
  valid: false,
  errors: [{ node: "n6", field: "template", message: "pick a template" }],
  warnings: [
    { node: "n5", field: "ports.cold", message: "port cold is not wired: users exit there" },
  ],
};

const ops = {
  "journeys.list": {
    journeys: [
      journey(),
      journey({
        id: "jrn_cart",
        key: "abandoned-cart",
        name: "Abandoned cart reminder with a very long name that keeps going past the column",
        status: "paused",
        live_version: 2,
        updated_at: ago(60 * 26),
      }),
      journey({
        id: "jrn_winback",
        key: "winback",
        name: "Win back lapsed customers",
        status: "draft",
        live_version: null,
        updated_at: ago(60 * 24 * 3),
      }),
      journey({ id: "jrn_bf", key: "bf", name: "Black Friday", kind: "broadcast" }),
    ],
    next: null,
  },
  "journeys.get": journey(),
  "journeys.node_types": nodeTypes,
  "journeys.validate": validation,
  "journeys.stats": stats,
  "journeys.update_draft": journey(),
  "flags.validate_expression": { valid: true, locality: "server", errors: [] },
  "templates.list": {
    templates: [
      { id: "tpl_welcome", key: "welcome", name: "Welcome", channel: "email", source: "stored" },
      {
        id: "tpl_tips",
        key: "tips",
        name: "Getting started tips",
        channel: "email",
        source: "stored",
      },
    ],
    next: null,
  },
};

const s = (name: string, route: string, extra: Partial<Shot> = {}): Shot => ({
  area: "journeys",
  name,
  route: `${P}${route}`,
  ops,
  widths: W,
  ...extra,
});

const card = (id: string) => `.react-flow__node [data-node="${id}"]`;

export const JOURNEY_SHOTS: Shot[] = [
  s("journeys", "/messaging/journeys", { waitFor: "Win back lapsed customers" }),
  s("journeys-new", "/messaging/journeys", { click: "New journey" }),
  s("builder", "/messaging/journeys/jrn_onb", {
    play: async (page) => {
      await page.locator(card("n5")).waitFor();
    },
  }),
  s("builder-problems", "/messaging/journeys/jrn_onb", {
    play: async (page) => {
      await page.locator(card("n6")).waitFor();
      await page.getByRole("button", { name: /problem/ }).click();
    },
  }),
  s("builder-sheet-branch", "/messaging/journeys/jrn_onb", {
    play: async (page) => {
      await page.locator(card("n3")).click();
      await page.keyboard.press("Enter");
      await page.getByRole("complementary").first().waitFor();
    },
  }),
  s("builder-sheet-custom", "/messaging/journeys/jrn_onb", {
    play: async (page) => {
      await page.locator(card("n5")).click();
      await page.keyboard.press("Enter");
      await page.getByText("Threshold").first().waitFor();
    },
  }),
  s("builder-palette", "/messaging/journeys/jrn_onb", {
    play: async (page) => {
      await page.locator(card("n1")).waitFor();
      await page.getByRole("button", { name: "Add node" }).click();
      await page.getByRole("listbox").waitFor();
    },
  }),
  s("builder-draft", "/messaging/journeys/jrn_winback", {
    play: async (page) => {
      await page.locator(card(TRIGGER)).waitFor();
    },
    ops: {
      ...ops,
      "journeys.get": journey({
        id: "jrn_winback",
        name: "Win back lapsed customers",
        status: "draft",
        live_version: null,
        draft: {
          schema: 1,
          trigger: { type: "cohort_entered", cohort: "coh_lapsed" },
          start: null,
          nodes: {},
          canvas: { trigger: { x: 0, y: 0 } },
        },
      }),
      "journeys.validate": {
        valid: false,
        errors: [{ node: null, field: "start", message: "the journey has no first node" }],
        warnings: [],
      },
    },
  }),
];
