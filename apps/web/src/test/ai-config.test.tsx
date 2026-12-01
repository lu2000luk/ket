// AI proxy configuration pages (OXU-344) against a mocked API: providers, alias targets, catalog, routing rules,
// guardrails, virtual keys, budgets and AI settings, plus the lib/ai helpers they share.
import { waitFor, within } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import { pageLabel } from "@/components/shell/app-shell";
import { dollarsToMicros, intOrNull, kexPosition, move, parseLines, splitVariant } from "@/lib/ai";
import { ApiError, type OpInput, type OpName } from "@/lib/api";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

const PERMS = ["ai:read", "ai:write", "ai:admin", "keys:read", "keys:write", "secrets:read"];
const admin = me({
  orgs: [
    org(
      "acme",
      [project("app", [env("production", "production"), env("staging", "staging")], PERMS)],
      "owner",
    ),
  ],
});
const BASE = "/acme/app/production/ai";

type Handlers = Partial<Record<OpName, (input: OpInput) => unknown>>;
const api = (ops: Handlers) => mockApi({ requests: signedIn(admin), ops });
const sent = (a: ReturnType<typeof api>, name: string) =>
  a.calls.filter((c) => c.name === name).map((c) => c.input as Record<string, unknown>);

const provider = (over: Record<string, unknown> = {}) => ({
  id: "prv_1",
  slug: "openrouter",
  name: "OpenRouter",
  api_type: "openrouter",
  base_url: "https://openrouter.ai/api/v1",
  auth: "default",
  headers: {},
  settings: { supports_stream: true },
  owner: "project",
  org_id: "org_acme",
  project_id: "prj_app",
  env_id: null,
  script_id: null,
  disabled: false,
  disabled_in: null,
  overridden_by: null,
  has_key: true,
  key: {
    secret_name: "k",
    values: [
      {
        env_id: "env_production",
        fingerprint: "sk-…a1b2",
        version: 1,
        updated_at: "2026-11-01T00:00:00Z",
      },
    ],
  },
  created_at: "2026-11-01T00:00:00Z",
  updated_at: "2026-11-01T00:00:00Z",
  ...over,
});
const status = {
  status: "operational",
  providers: [
    {
      provider_id: "prv_1",
      slug: "openrouter",
      api_type: "openrouter",
      status: "degraded",
      usable: true,
      unusable_reason: null,
      targets: [],
    },
  ],
};

/** The page's one create button once the list is known empty: the empty state's (the header's steps aside). */
async function oneButton(name: string) {
  await waitFor(() =>
    expect(document.querySelector("[data-slot=empty-state] button")).toBeTruthy(),
  );
  return within(document.body).getByRole("button", { name });
}

describe("lib/ai helpers", () => {
  it("moves, splits variants, parses money and KEX positions", () => {
    expect(move(["a", "b", "c"], 0, 2)).toEqual(["b", "c", "a"]);
    expect(move(["a", "b"], 0, -1)).toEqual(["a", "b"]);
    expect(splitVariant("smart:nitro")).toEqual(["smart", "nitro"]);
    expect(parseLines(" \\d{13,16}\n\na,b\n\\d{13,16}")).toEqual(["\\d{13,16}", "a,b"]);
    expect(splitVariant("openrouter/x:y")).toEqual(["openrouter/x:y", ""]);
    expect(dollarsToMicros("$12.50")).toBe(12_500_000);
    expect(dollarsToMicros("-1")).toBeNull();
    expect(intOrNull("")).toBeNull();
    expect(intOrNull("1.5")).toBeUndefined();
    expect(kexPosition({ line: 2, col: 7 })).toBe("2:7");
    expect(kexPosition({})).toBeNull();
  });

  it("names the catalog and presets tabs after Models in the breadcrumb", () => {
    expect(pageLabel(`${BASE}/catalog`, "/acme/app/production")).toBe("Models");
    expect(pageLabel(`${BASE}/presets/prs_1`, "/acme/app/production")).toBe("Models");
  });
});

describe("/ai/providers", () => {
  it("lists providers with health and turns an org provider off only in this env", async () => {
    const a = api({
      "ai_providers.list": () => ({
        providers: [
          provider(),
          provider({ id: "prv_2", slug: "shared", name: "Shared", owner: "org", project_id: null }),
        ],
        next: null,
      }),
      "ai_status.get": () => status,
      "ai_providers.update": (i) => provider({ id: i.id, disabled: true }),
    });
    const { findByRole, getByRole, user } = renderRoute(`${BASE}/providers`, { api: a });
    const table = await findByRole("table", { name: "Providers" });
    expect(await within(table).findByText("Degraded")).toBeTruthy();
    expect(within(table).getAllByText("sk-…a1b2")).toHaveLength(2);
    await user.click(getByRole("switch", { name: "Use Shared in Production" }));
    await waitFor(() => expect(sent(a, "ai_providers.update")).toHaveLength(1));
    expect(sent(a, "ai_providers.update")[0]).toEqual({
      org_id: "org_acme",
      project_id: "prj_app",
      id: "prv_2",
      disabled: true,
      env_id: "env_production",
    });
  });

  it("creates a provider with a write-only key", async () => {
    const a = api({
      "ai_providers.list": () => ({ providers: [], next: null }),
      "ai_status.get": () => ({ status: "operational", providers: [] }),
      "ai_providers.presets": () => ({ presets: [] }),
      "ai_providers.templates": () => ({ templates: [] }),
      "ai_providers.create": (i) => provider({ slug: i.slug, name: "Groq" }),
    });
    const { findAllByRole, findByRole, user } = renderRoute(`${BASE}/providers`, { api: a });
    await user.click(await oneButton("Add provider"));
    const sheet = await findByRole("dialog");
    await user.type(within(sheet).getByLabelText(/^Name/), "Groq");
    await user.type(within(sheet).getByLabelText("Slug"), "groq");
    await user.type(within(sheet).getByLabelText("Base URL"), "https://api.groq.com/openai/v1");
    await user.type(within(sheet).getByLabelText(/^API key/, { selector: "input" }), "gsk_secret");
    await user.click(within(sheet).getByRole("button", { name: "Create" }));
    await waitFor(() => expect(sent(a, "ai_providers.create")).toHaveLength(1));
    expect(sent(a, "ai_providers.create")[0]).toMatchObject({
      org_id: "org_acme",
      project_id: "prj_app",
      slug: "groq",
      name: "Groq",
      base_url: "https://api.groq.com/openai/v1",
      api_type: "openai",
      api_key: "gsk_secret",
    });
  });

  it("edits the request parameters and undoes a saved auto-correction", async () => {
    const corrected = {
      "gpt-5.1": {
        max_tokens_param: "max_completion_tokens",
        drop_params: ["temperature"],
        at: "2026-11-30T10:00:00Z",
        warning: "params: max_tokens sent as max_completion_tokens",
      },
    };
    const oai = provider({
      slug: "oai",
      name: "OpenAI",
      api_type: "openai",
      base_url: "https://api.openai.com/v1",
      settings: {},
      param_corrections: corrected,
    });
    const a = api({
      "ai_providers.list": () => ({ providers: [oai], next: null }),
      "ai_status.get": () => ({ status: "operational", providers: [] }),
      "ai_providers.undo_correction": () => ({ ...oai, param_corrections: {} }),
      "ai_providers.update": () => oai,
    });
    const { findByRole, findByText, user } = renderRoute(`${BASE}/providers`, { api: a });
    await user.click(await findByText("OpenAI"));
    const sheet = await findByRole("dialog");
    const group = within(sheet).getByRole("group", { name: "Request parameters" });
    expect(within(group).getByText("Sends max_completion_tokens · Drops temperature")).toBeTruthy();
    expect(within(group).getByText(corrected["gpt-5.1"].warning)).toBeTruthy();

    await user.click(within(group).getByRole("button", { name: "Undo the correction of gpt-5.1" }));
    await waitFor(() => expect(sent(a, "ai_providers.undo_correction")).toHaveLength(1));
    expect(sent(a, "ai_providers.undo_correction")[0]).toEqual({
      org_id: "org_acme",
      project_id: "prj_app",
      id: "prv_1",
      upstream_model: "gpt-5.1",
    });
    await waitFor(() =>
      expect(within(group).queryByText(/Sends max_completion_tokens/)).toBeNull(),
    );

    // turning auto-correct off also turns saving off
    const save = within(group).getByRole("switch", { name: "Save auto-corrections" });
    expect(save.getAttribute("aria-checked")).toBe("true");
    await user.click(
      within(group).getByRole("switch", { name: "Auto-correct rejected parameters" }),
    );
    expect(save.getAttribute("aria-checked")).toBe("false");
    await user.click(within(sheet).getByRole("button", { name: "Save" }));
    await waitFor(() => expect(sent(a, "ai_providers.update")).toHaveLength(1));
    expect(sent(a, "ai_providers.update")[0].settings).toEqual({ auto_correct_params: false });
  });
});

const alias = {
  id: "mal_1",
  slug: "smart",
  kind: "chat",
  description: "Best quality",
  usage_description: null,
  tags: [],
  requires: [],
  default_params: {},
  reserved: false,
  updated_at: "2026-11-20T00:00:00Z",
  mappings: [
    {
      env_id: "env_production",
      targets: [
        {
          provider_id: "prv_1",
          upstream_model: "anthropic/claude-sonnet-4.5",
          priority: 0,
          weight: 1,
        },
      ],
      strategy: "priority_weighted",
      sticky: true,
      on_client_abort: "cancel",
      on_client_abort_when: null,
      total_timeout_ms: 600000,
      retry: { max_attempts: 2, retry_on: ["rate_limited"] },
      response_cache: { enabled: false, ttl_s: 3600 },
      updated_at: null,
    },
  ],
};

describe("/ai/models/$alias", () => {
  it("edits this env's targets and saves them with set_targets", async () => {
    const a = api({
      "ai_aliases.get": () => alias,
      "ai_providers.list": () => ({ providers: [provider()], next: null }),
      "ai_status.get": () => status,
      "ai_aliases.set_targets": () => ({
        alias: "smart",
        mapping: alias.mappings[0],
        warnings: [],
      }),
    });
    const { findByLabelText, getByRole, user } = renderRoute(`${BASE}/models/smart`, { api: a });
    const model = await findByLabelText("Model of target 1");
    await user.clear(model);
    await user.type(model, "openai/gpt-5-mini");
    await user.type(getByRole("textbox", { name: "Weight of target 1" }), "0");
    await user.click(getByRole("button", { name: "Save Production targets" }));
    await waitFor(() => expect(sent(a, "ai_aliases.set_targets")).toHaveLength(1));
    expect(sent(a, "ai_aliases.set_targets")[0]).toMatchObject({
      env_id: "env_production",
      alias: "smart",
      targets: [
        { provider_id: "prv_1", upstream_model: "openai/gpt-5-mini", priority: 0, weight: 10 },
      ],
      strategy: "priority_weighted",
      sticky: true,
      on_client_abort: "cancel",
      retry: { max_attempts: 2, retry_on: ["rate_limited"] },
    });
  });
});

describe("/ai/catalog", () => {
  it("turns direct access on for a model", async () => {
    const a = api({
      "ai_providers.list": () => ({ providers: [provider()], next: null }),
      "ai_catalog.list": () => ({
        models: [
          {
            model: "openrouter/openai/gpt-5-mini",
            provider_id: "prv_1",
            provider_slug: "openrouter",
            upstream_model: "openai/gpt-5-mini",
            origin: "sync",
            overridden: false,
            direct_access: false,
            on_client_abort: "cancel",
            effective_from: null,
            data: {
              kind: "chat",
              name: "GPT-5 mini",
              context_window: 400000,
              price_input: 250000,
              price_output: 2000000,
            },
          },
        ],
        next: null,
      }),
      "ai_direct_models.set": (i) => ({ ...i, updated_at: null }),
    });
    const { findByRole, user } = renderRoute(`${BASE}/catalog`, { api: a });
    const table = await findByRole("table", { name: "Catalog" });
    expect(await within(table).findByText("$0.25")).toBeTruthy();
    expect(within(table).getByText("400K")).toBeTruthy();
    await user.click(
      within(table).getByRole("switch", { name: "Direct access to openrouter/openai/gpt-5-mini" }),
    );
    await waitFor(() =>
      expect(sent(a, "ai_direct_models.set")[0]).toEqual({
        env_id: "env_production",
        provider_id: "prv_1",
        upstream_model: "openai/gpt-5-mini",
        enabled: true,
      }),
    );
  });

  it("does not offer to save a client abort for a model without direct access", async () => {
    const a = api({
      "ai_providers.list": () => ({ providers: [provider()], next: null }),
      "ai_catalog.list": () => ({
        models: [
          {
            model: "openrouter/openai/gpt-5-mini",
            provider_id: "prv_1",
            provider_slug: "openrouter",
            upstream_model: "openai/gpt-5-mini",
            origin: "sync",
            overridden: false,
            direct_access: false,
            on_client_abort: null,
            effective_from: null,
            data: { kind: "chat", name: "GPT-5 mini" },
          },
        ],
        next: null,
      }),
    });
    const { findByRole, findByText, user } = renderRoute(`${BASE}/catalog`, { api: a });
    const table = await findByRole("table", { name: "Catalog" });
    await user.click(await within(table).findByText("GPT-5 mini"));
    const sheet = await findByRole("dialog");
    expect(await findByText(/Turn direct access on first/)).toBeTruthy();
    expect(within(sheet).queryByRole("button", { name: /^Save for/ })).toBeNull();
  });

  it("marks models that follow the default and resets an explicit choice to it", async () => {
    const model = (upstream: string, over: Record<string, unknown>) => ({
      model: `openrouter/${upstream}`,
      provider_id: "prv_1",
      provider_slug: "openrouter",
      upstream_model: upstream,
      origin: "sync",
      overridden: false,
      on_client_abort: null,
      effective_from: null,
      data: { kind: "chat", name: upstream },
      ...over,
    });
    const a = api({
      "ai_providers.list": () => ({ providers: [provider()], next: null }),
      "ai_catalog.list": () => ({
        models: [
          model("by-default", { direct_access: true, direct_access_source: "default" }),
          model("blocked", { direct_access: false, direct_access_source: "explicit" }),
        ],
        next: null,
      }),
      "ai_direct_models.set": (i) => ({ ...i, explicit: false, updated_at: null }),
    });
    const { findByRole, findByText, user } = renderRoute(`${BASE}/catalog`, { api: a });
    const table = await findByRole("table", { name: "Catalog" });
    await within(table).findByText("by-default");
    const rows = within(table).getAllByRole("row");
    const row = (name: string) => rows.find((r) => within(r).queryByText(name)) as HTMLElement;
    expect(within(row("by-default")).getByText("Default (on)")).toBeTruthy();
    expect(within(row("blocked")).queryByText(/^Default/)).toBeNull();
    // only an explicit choice can be reset
    await user.click(within(row("by-default")).getByRole("button", { name: /^Actions for/ }));
    await findByText("Edit", { selector: "[role=menuitem] *, [role=menuitem]" });
    expect(document.body.textContent).not.toContain("Reset direct access to default");
    await user.keyboard("{Escape}");
    await user.click(within(row("blocked")).getByRole("button", { name: /^Actions for/ }));
    await user.click(await findByText("Reset direct access to default"));
    await waitFor(() =>
      expect(sent(a, "ai_direct_models.set")[0]).toEqual({
        env_id: "env_production",
        provider_id: "prv_1",
        upstream_model: "blocked",
        enabled: null,
      }),
    );
  });
});

const rule = (id: string, name: string) => ({
  id,
  name,
  when: "request.stream",
  // biome-ignore lint/suspicious/noThenProperty: the routing rule field is named `then`
  then: { route: "fast" },
  enabled: true,
  position: 0,
  updated_at: "2026-11-20T00:00:00Z",
});

describe("/ai/routing", () => {
  it("reorders rules with the arrow buttons", async () => {
    const a = api({
      "ai_routing_rules.list": () => ({
        rules: [rule("rtr_1", "First"), rule("rtr_2", "Second")],
        next: null,
      }),
      "ai_routing_rules.reorder": () => ({ rules: [] }),
    });
    const { findByRole, user } = renderRoute(`${BASE}/routing`, { api: a });
    await user.click(await findByRole("button", { name: "Move First down" }));
    await waitFor(() =>
      expect(sent(a, "ai_routing_rules.reorder")[0]).toEqual({
        env_id: "env_production",
        ids: ["rtr_2", "rtr_1"],
      }),
    );
  });

  it("shows a KEX error at its line and column", async () => {
    const a = api({
      "ai_routing_rules.list": () => ({ rules: [], next: null }),
      "ai_routing_rules.create": () => {
        throw new ApiError(400, "invalid_input", "when: 1:9: unknown variable reqest", {
          field: "when",
          line: 1,
          col: 9,
        });
      },
    });
    const { findAllByRole, findByRole, user } = renderRoute(`${BASE}/routing`, { api: a });
    await user.click(await oneButton("New rule"));
    const sheet = await findByRole("dialog");
    await user.type(within(sheet).getByLabelText("Name"), "Big");
    await user.type(within(sheet).getByLabelText("Condition"), "reqest.x > 1");
    await user.type(within(sheet).getByLabelText(/^Route to/), "smart");
    await user.click(within(sheet).getByRole("button", { name: "Create" }));
    expect((await within(sheet).findAllByText("1:9")).length).toBeGreaterThan(0);
    expect(sent(a, "ai_routing_rules.create")[0]).toMatchObject({
      name: "Big",
      when: "reqest.x > 1",
      // biome-ignore lint/suspicious/noThenProperty: the routing rule field is named `then`
      then: { route: "smart" },
      enabled: true,
    });
  });
});

describe("/ai/guardrails", () => {
  it("creates a regex deny check from its form", async () => {
    const a = api({
      "ai_guardrails.list": () => ({ guardrails: [], next: null }),
      "ai_guardrails.create": (i) => ({ ...i, id: "grd_1" }),
    });
    const { findAllByRole, findByRole, findByText, user } = renderRoute(`${BASE}/guardrails`, {
      api: a,
    });
    await user.click(await oneButton("New guardrail"));
    const sheet = await findByRole("dialog");
    await user.type(within(sheet).getByLabelText("Name"), "No secrets");
    await user.click(within(sheet).getByRole("combobox", { name: "Kind" }));
    await user.click(await findByText("Pattern deny"));
    await user.type(within(sheet).getByLabelText(/^Patterns/), "sk-[[a-z]+");
    await user.click(within(sheet).getByRole("switch", { name: "Case insensitive" }));
    // the requested models: one model field per name
    await user.type(within(sheet).getByLabelText("Requested models 1"), "smart");
    await user.click(within(sheet).getByRole("button", { name: "Add model" }));
    await user.type(within(sheet).getByLabelText("Requested models 2"), "openai/gpt-4o");
    await user.click(within(sheet).getByRole("button", { name: "Create" }));
    await waitFor(() => expect(sent(a, "ai_guardrails.create")).toHaveLength(1));
    expect(sent(a, "ai_guardrails.create")[0]).toEqual({
      env_id: "env_production",
      name: "No secrets",
      check_kind: "regex_deny",
      stage: "pre",
      action: "block",
      config: { patterns: ["sk-[a-z]+"], case_insensitive: true },
      applies_to: { models: ["smart", "openai/gpt-4o"] },
      enabled: true,
    });
  });

  it("keeps commas inside regex patterns and unknown config keys when an existing check is saved", async () => {
    const g = {
      id: "grd_1",
      name: "Cards",
      check_kind: "regex_deny",
      stage: "pre",
      action: "block",
      config: { patterns: [String.raw`\b\d{13,16}\b`], future_key: 1 },
      applies_to: {},
      stream_mode: "flag",
      enabled: true,
      position: 0,
      updated_at: "2026-11-20T00:00:00Z",
    };
    const a = api({
      "ai_guardrails.list": () => ({ guardrails: [g], next: null }),
      "ai_guardrails.update": (i) => ({ ...g, ...i }),
    });
    const { findByRole, user } = renderRoute(`${BASE}/guardrails`, { api: a });
    await user.click(await findByRole("button", { name: /^Cards/ }));
    const sheet = await findByRole("dialog");
    await user.type(within(sheet).getByLabelText("Name"), " v2");
    await user.click(within(sheet).getByRole("button", { name: "Save" }));
    await waitFor(() => expect(sent(a, "ai_guardrails.update")).toHaveLength(1));
    expect(sent(a, "ai_guardrails.update")[0]?.config).toEqual({
      patterns: [String.raw`\b\d{13,16}\b`],
      future_key: 1,
    });
  });
});

const vk = {
  id: "vk_1",
  name: "iOS app",
  display_prefix: "ket_vk_7Hq2",
  allowed_aliases: ["smart"],
  allow_raw_models: false,
  allowed_origins: [],
  callback_hosts: [],
  bound_user_id: null,
  require_user_token: false,
  budget_id: null,
  rate_limits: { rpm: 60 },
  expires_at: null,
  last_used_at: null,
  revoked: false,
  inserted_at: "2026-11-01T00:00:00Z",
};

describe("/ai/keys", () => {
  it("creates a virtual key and shows its token once", async () => {
    const a = api({
      "ai_virtual_keys.list": () => ({ virtual_keys: [], next: null }),
      "ai_budgets.list": () => ({ budgets: [], next: null }),
      "ai_virtual_keys.create": () => ({ token: "ket_vk_secret_token", virtual_key: vk }),
    });
    const { findAllByRole, findByRole, findByText, user } = renderRoute(`${BASE}/keys`, { api: a });
    await user.click(await oneButton("New virtual key"));
    const sheet = await findByRole("dialog");
    await user.type(within(sheet).getByLabelText("Name"), "iOS app");
    await user.type(within(sheet).getByLabelText(/^Allowed aliases/), "smart\nfast");
    await user.type(within(sheet).getByLabelText(/^RPM/), "60");
    await user.click(within(sheet).getByRole("button", { name: "Create" }));
    expect(await findByText("ket_vk_secret_token")).toBeTruthy();
    expect(sent(a, "ai_virtual_keys.create")[0]).toMatchObject({
      env_id: "env_production",
      name: "iOS app",
      allowed_aliases: ["smart", "fast"],
      rate_limits: { rpm: 60 },
      budget_id: null,
      store_conversations: null,
    });
  });

  it("overrides Store conversations for one key", async () => {
    const a = api({
      "ai_virtual_keys.list": () => ({ virtual_keys: [vk], next: null }),
      "ai_budgets.list": () => ({ budgets: [], next: null }),
      "ai_virtual_keys.update": (i) => ({ ...vk, ...i }),
    });
    const { findByRole, findByText, user } = renderRoute(`${BASE}/keys`, { api: a });
    await user.click(await findByText("iOS app"));
    const sheet = await findByRole("dialog");
    const store = within(sheet).getByRole("combobox", { name: "Store conversations" });
    expect(store.textContent).toContain("Environment setting");
    await user.click(store);
    await user.click(await findByText("Off", { selector: "[role=option], [role=option] *" }));
    await user.click(within(sheet).getByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(sent(a, "ai_virtual_keys.update")[0]).toMatchObject({ store_conversations: false }),
    );
  });

  it("revokes only after the key's name is typed", async () => {
    const a = api({
      "ai_virtual_keys.list": () => ({ virtual_keys: [vk], next: null }),
      "ai_budgets.list": () => ({ budgets: [], next: null }),
      "ai_virtual_keys.revoke": () => ({ ...vk, revoked: true }),
    });
    const { findByText, findByRole, user } = renderRoute(`${BASE}/keys`, { api: a });
    await user.click(await findByText("iOS app"));
    const sheet = await findByRole("dialog");
    await user.click(within(sheet).getByRole("button", { name: "Revoke" }));
    const confirm = await findByRole("alertdialog");
    const go = within(confirm).getByRole("button", { name: "Revoke" });
    expect(go.hasAttribute("disabled")).toBe(true);
    await user.type(within(confirm).getByLabelText("Type iOS app to confirm"), "iOS app");
    await user.click(go);
    await waitFor(() =>
      expect(sent(a, "ai_virtual_keys.revoke")[0]).toEqual({
        env_id: "env_production",
        id: "vk_1",
      }),
    );
  });
});

describe("/ai/budgets", () => {
  it("shows live usage and creates a budget in micro-USD", async () => {
    const budget = {
      id: "bud_1",
      name: "Monthly",
      scope: "env",
      scope_id: null,
      period: "month",
      limit_cost_micros: 100_000_000,
      limit_tokens: null,
      mode: "soft",
      action: "block",
      alert_thresholds: [80],
      enabled: true,
      updated_at: "2026-11-01T00:00:00Z",
    };
    const a = api({
      "ai_budgets.list": () => ({ budgets: [budget], next: null }),
      "ai_budgets.status": () => ({
        budget,
        spent: { cost_micros: 64_000_000, tokens: 1, requests: 1 },
        used_percent: 64,
        exceeded: false,
        window_start: "2026-11-01T00:00:00Z",
        window_end: "2026-12-01T00:00:00Z",
      }),
      "ai_rate_limits.list": () => ({ rate_limits: [], next: null }),
      "ai_budgets.create": (i) => ({ ...budget, ...i, id: "bud_2" }),
    });
    const { findByRole, findByText, user } = renderRoute(`${BASE}/budgets`, { api: a });
    expect(
      (await findByRole("progressbar", { name: "Monthly used" })).getAttribute("aria-valuenow"),
    ).toBe("64");
    expect(await findByText(/64%/)).toBeTruthy();
    await user.click(await findByRole("button", { name: "New budget" }));
    const sheet = await findByRole("dialog");
    await user.type(within(sheet).getByLabelText("Name"), "Daily");
    await user.type(within(sheet).getByLabelText(/^Spend limit/), "25.5");
    await user.click(within(sheet).getByRole("button", { name: "Create" }));
    await waitFor(() => expect(sent(a, "ai_budgets.create")).toHaveLength(1));
    expect(sent(a, "ai_budgets.create")[0]).toMatchObject({
      env_id: "env_production",
      name: "Daily",
      scope: "env",
      period: "month",
      limit_cost_micros: 25_500_000,
      limit_tokens: null,
      alert_thresholds: [80, 100],
      action: "block",
      enabled: true,
    });
  });
});

describe("/ai/settings", () => {
  it("saves only the settings that were changed", async () => {
    const settings = {
      env_id: "env_production",
      log_level: "metadata",
      body_retention_days: 30,
      redact_patterns: [],
      drain_max_ms: null,
      store_media: false,
      media_retention_days: 30,
      // under 1 MiB: shown as 0 MB, must neither block the save nor be rewritten
      media_max_bytes: 400_000,
      files_retention_days: 14,
      video_job_ttl_min: 120,
    };
    const a = api({
      "ai_settings.get": () => settings,
      "ai_satisfaction.get_settings": () => ({
        env_id: "env_production",
        enabled: false,
        judge_sample: 0.05,
        confidence_threshold: 0.6,
      }),
      "ai_settings.update": (i) => ({ ...settings, ...i }),
      "ai_direct_models.get_default": () => ({ project: false, env: null, effective: false }),
    });
    const { findByRole, getByRole, getByLabelText, user } = renderRoute(`${BASE}/settings`, {
      api: a,
    });
    await user.click(await findByRole("button", { name: "Full" }));
    await user.click(getByRole("switch", { name: "Store generated media" }));
    await user.clear(getByLabelText(/^File retention/));
    await user.click(getByRole("button", { name: "Save settings" }));
    await waitFor(() => expect(sent(a, "ai_settings.update")).toHaveLength(1));
    expect(sent(a, "ai_settings.update")[0]).toEqual({
      env_id: "env_production",
      log_level: "full",
      store_media: true,
      files_retention_days: 0,
    });
    expect(sent(a, "ai_satisfaction.update_settings")).toHaveLength(0);
    expect(sent(a, "ai_direct_models.set_default")).toHaveLength(0);
  });

  it("sets the direct access default for the project and overrides it for this env", async () => {
    const a = api({
      "ai_settings.get": () => ({
        env_id: "env_production",
        log_level: "metadata",
        body_retention_days: 30,
        redact_patterns: [],
        drain_max_ms: null,
        store_media: false,
        media_retention_days: 30,
        media_max_bytes: 536_870_912,
        files_retention_days: null,
        video_job_ttl_min: 120,
      }),
      "ai_satisfaction.get_settings": () => ({
        env_id: "env_production",
        enabled: false,
        judge_sample: 0.05,
        confidence_threshold: 0.6,
      }),
      "ai_direct_models.get_default": () => ({ project: false, env: null, effective: false }),
      "ai_direct_models.set_default": (i) => ({ project: true, env: null, effective: true, ...i }),
    });
    const { findByRole, findByText, getByRole, user } = renderRoute(`${BASE}/settings`, {
      api: a,
    });
    await user.click(
      await findByRole("switch", {
        name: "New catalog models allow direct access in all environments",
      }),
    );
    const envSelect = getByRole("combobox", { name: /^In / });
    expect(envSelect.textContent).toContain("Same as project (On)");
    await user.click(envSelect);
    await user.click(await findByText("Off", { selector: "[role=option], [role=option] *" }));
    await user.click(getByRole("button", { name: "Save settings" }));
    await waitFor(() => expect(sent(a, "ai_direct_models.set_default")).toHaveLength(2));
    expect(sent(a, "ai_direct_models.set_default")).toEqual([
      { project_id: "prj_app", enabled: true },
      { project_id: "prj_app", env_id: "env_production", enabled: false },
    ]);
    expect(sent(a, "ai_settings.update")).toHaveLength(0);
  });

  it("sets AI request templating for the project and overrides it for this env", async () => {
    const a = api({
      "ai_settings.get": () => ({
        env_id: "env_production",
        log_level: "metadata",
        body_retention_days: 30,
        redact_patterns: [],
        drain_max_ms: null,
        store_media: false,
        media_retention_days: 30,
        media_max_bytes: 536_870_912,
        files_retention_days: null,
        video_job_ttl_min: 120,
      }),
      "ai_satisfaction.get_settings": () => ({
        env_id: "env_production",
        enabled: false,
        judge_sample: 0.05,
        confidence_threshold: 0.6,
      }),
      "ai_direct_models.get_default": () => ({ project: false, env: null, effective: false }),
      "ai_prompts.get_templating": () => ({ project: "off", env: null, effective: "off" }),
      "ai_prompts.set_templating": (i) => ({ project: "on", env: null, effective: "on", ...i }),
    });
    const { findAllByRole, findByRole, findByText, getByRole, user } = renderRoute(
      `${BASE}/settings`,
      { api: a },
    );
    await user.click(await findByRole("combobox", { name: "All environments" }));
    await user.click(await findByText("Expand", { selector: "[role=option], [role=option] *" }));
    const envSelects = getByRole("region", { name: "Request templating" });
    const envSelect = within(envSelects).getByRole("combobox", { name: /^In / });
    expect(envSelect.textContent).toContain("Same as project (Expand)");
    await user.click(envSelect);
    // the project select's closed popup stays mounted: take the open one's option
    const rejects = await findAllByRole("option", { name: "Reject" });
    await user.click(rejects[rejects.length - 1]);
    await user.click(getByRole("button", { name: "Save settings" }));
    await waitFor(() => expect(sent(a, "ai_prompts.set_templating")).toHaveLength(2));
    expect(sent(a, "ai_prompts.set_templating")).toEqual([
      { project_id: "prj_app", mode: "on" },
      { project_id: "prj_app", env_id: "env_production", mode: "reject" },
    ]);
    expect(sent(a, "ai_direct_models.set_default")).toHaveLength(0);
  });

  it("turns Store conversations off for this env (owner item 3i)", async () => {
    const a = api({
      "ai_settings.get": () => ({
        env_id: "env_production",
        log_level: "metadata",
        body_retention_days: 30,
        redact_patterns: [],
        drain_max_ms: null,
        store_media: false,
        media_retention_days: 30,
        media_max_bytes: 536_870_912,
        files_retention_days: null,
        video_job_ttl_min: 120,
      }),
      "ai_satisfaction.get_settings": () => ({
        env_id: "env_production",
        enabled: false,
        judge_sample: 0.05,
        confidence_threshold: 0.6,
      }),
      "ai_direct_models.get_default": () => ({ project: false, env: null, effective: false }),
      "ai_prompts.get_templating": () => ({ project: "off", env: null, effective: "off" }),
      "ai_conversations.get_storage": () => ({ project: true, env: null, effective: true }),
      "ai_conversations.set_storage": (i) => ({
        project: true,
        env: false,
        effective: false,
        ...i,
      }),
    });
    const { findByRole, findByText, getByRole, user } = renderRoute(`${BASE}/settings`, {
      api: a,
    });
    const section = await findByRole("region", { name: "Store conversations" });
    const envSelect = within(section).getByRole("combobox", { name: /^In / });
    expect(envSelect.textContent).toContain("Same as project (On)");
    await user.click(envSelect);
    await user.click(await findByText("Off", { selector: "[role=option], [role=option] *" }));
    await user.click(getByRole("button", { name: "Save settings" }));
    await waitFor(() => expect(sent(a, "ai_conversations.set_storage")).toHaveLength(1));
    expect(sent(a, "ai_conversations.set_storage")[0]).toEqual({
      project_id: "prj_app",
      env_id: "env_production",
      enabled: false,
    });
    expect(sent(a, "ai_prompts.set_templating")).toHaveLength(0);
  });
});
