// The catalog's model tools against a mocked API: the shared ModelCombobox (catalog suggestions per provider, free
// text kept, the placeholder following the provider), the Add / Edit model form (ai_catalog.override), Reset from
// the row menu, and "Add models to provider" (ai_catalog.import dry run, prefix and conflict choices, then Add).
import { waitFor, within } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import { vendorPrefix } from "@/components/ai/catalog-import";
import { catalogQuery, suggestions } from "@/components/ai/model-combobox";
import { modelData } from "@/components/ai/model-form";
import { type CatalogModel, microsToDollars, shortTokens } from "@/lib/ai";
import type { OpInput, OpName } from "@/lib/api";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

const PERMS = ["ai:read", "ai:write", "ai:admin"];
const admin = me({
  orgs: [org("acme", [project("app", [env("production", "production")], PERMS)], "owner")],
});
const BASE = "/acme/app/production/ai";
type Handlers = Partial<Record<OpName, (input: OpInput) => unknown>>;
const api = (ops: Handlers) => mockApi({ requests: signedIn(admin), ops });
const sent = (a: ReturnType<typeof api>, name: string) =>
  a.calls.filter((c) => c.name === name).map((c) => c.input as Record<string, unknown>);

const provider = (id: string, slug: string) => ({
  id,
  slug,
  name: slug,
  api_type: "openai",
  base_url: `https://${slug}.example/v1`,
  auth: "default",
  headers: {},
  settings: {},
  owner: "project",
  org_id: "org_acme",
  project_id: "prj_app",
  env_id: null,
  script_id: null,
  disabled: false,
  disabled_in: null,
  overridden_by: null,
  has_key: true,
  key: null,
  created_at: "2026-11-01T00:00:00Z",
  updated_at: "2026-11-01T00:00:00Z",
});
const providers = {
  providers: [provider("prv_oai", "openai"), provider("prv_cm", "crossmodel")],
  next: null,
};

const model = (
  pid: string,
  slug: string,
  id: string,
  data: CatalogModel["data"],
  over: Partial<CatalogModel> = {},
): CatalogModel => ({
  model: `${slug}/${id}`,
  provider_id: pid,
  provider_slug: slug,
  upstream_model: id,
  origin: "sync",
  overridden: false,
  direct_access: false,
  on_client_abort: null,
  effective_from: null,
  data,
  ...over,
});
const gpt = model("prv_oai", "openai", "gpt-6-luna", {
  kind: "chat",
  context_window: 400_000,
  price_input: 1_250_000,
  price_output: 10_000_000,
});
const hy = model(
  "prv_cm",
  "crossmodel",
  "tencent/hy4-flash",
  {
    kind: "chat",
    context_window: 1_048_576,
    price_input: 80_000,
    price_output: 320_000,
    capabilities: ["tools"],
  },
  { origin: "override", overridden: true },
);
// the catalog filtered the way the server filters it
const catalog = (i: OpInput) => ({
  models: [gpt, hy].filter(
    (m) =>
      (!i.provider_id || m.provider_id === i.provider_id) &&
      (!i.q || m.upstream_model.includes(String(i.q))),
  ),
  next: null,
});

describe("model helpers", () => {
  it("narrows to a typed provider slug and lists aliases first", () => {
    const ps = [{ id: "prv_oai", slug: "openai" }];
    expect(catalogQuery("openai/gpt", undefined, ps)).toEqual({ provider_id: "prv_oai", q: "gpt" });
    expect(catalogQuery("smart", undefined, ps)).toEqual({ q: "smart" });
    expect(catalogQuery("", "prv_cm", ps)).toEqual({ provider_id: "prv_cm" });
    expect(catalogQuery("x", null, ps)).toEqual({ q: "x" });
    expect(
      suggestions("sm", false, [gpt], [{ slug: "smart" }, { slug: "fast" }]).map((s) => s.value),
    ).toEqual(["smart", "openai/gpt-6-luna"]);
    expect(suggestions("", true, [gpt], [{ slug: "smart" }]).map((s) => s.value)).toEqual([
      "gpt-6-luna",
    ]);
    expect(shortTokens(1_048_576)).toBe("1.05M");
    expect(shortTokens(200_000)).toBe("200K");
    expect(microsToDollars(3_750_000)).toBe("3.75");
    expect(vendorPrefix(["a", "tencent/hy4"])).toBe("tencent/");
    expect(vendorPrefix(["a"])).toBeNull();
    expect(vendorPrefix(["openai/gpt-5", "tencent/hy4"])).toBe("vendor/");
  });

  it("builds override data: cleared fields are null on an edit, left out on a new model", () => {
    const values = {
      price_input: "0.08",
      price_output: "",
      price_cache_read: "",
      price_cache_write_5m: "",
      price_request: "",
      context_window: "1048576",
      max_output: "",
      name: "",
      release_date: "2026-11-16",
    };
    const f = { kind: "chat" as const, capabilities: ["tools"], values, other: {} };
    expect(modelData({}, f, false)).toEqual({
      kind: "chat",
      capabilities: ["tools"],
      price_input: 80_000,
      context_window: 1_048_576,
      release_date: "2026-11-16",
    });
    // an edit sends only what changed (merged into the override), so the rest keeps following the catalog
    const row = {
      kind: "chat",
      capabilities: ["tools"],
      price_input: 80_000,
      price_output: 5,
      context_window: 1_048_576,
      release_date: "2026-11-16",
      tokenizer: "GPT",
    };
    expect(modelData(row, f, true)).toEqual({ price_output: null });
    expect(modelData(row, { ...f, kind: "embedding", capabilities: [] }, true)).toEqual({
      kind: "embedding",
      capabilities: [],
      price_output: null,
    });
    expect(modelData({}, { ...f, values: { ...values, price_input: "abc" } }, false)).toBeNull();
    expect(modelData({}, { ...f, values: { ...values, release_date: "soon" } }, false)).toBeNull();
  });

  it("puts request-param overrides in the data; an empty drop list means the provider's", () => {
    const values = {
      price_input: "",
      price_output: "",
      price_cache_read: "",
      price_cache_write_5m: "",
      price_request: "",
      context_window: "",
      max_output: "",
      name: "",
      release_date: "",
    };
    const params = {
      max_tokens_param: "max_tokens",
      drop_params: [] as string[],
      force_reasoning_effort: "none",
    };
    const f = { kind: "chat" as const, capabilities: [], values, params, other: {} };
    expect(modelData({}, f, false)).toEqual({
      kind: "chat",
      capabilities: [],
      max_tokens_param: "max_tokens",
      force_reasoning_effort: "none",
    });
    const row = {
      kind: "chat",
      capabilities: [],
      drop_params: ["top_p"],
      max_tokens_param: "max_tokens",
    };
    expect(modelData(row, f, true)).toEqual({ drop_params: null, force_reasoning_effort: "none" });
  });

  it("puts the effort levels and default in the data; cleared levels follow the param matrix again", () => {
    const values = {
      price_input: "",
      price_output: "",
      price_cache_read: "",
      price_cache_write_5m: "",
      price_request: "",
      context_window: "",
      max_output: "",
      name: "",
      release_date: "",
    };
    const params = {
      max_tokens_param: null,
      drop_params: null,
      force_reasoning_effort: null,
      effort_levels: ["low", "high"],
      default_effort: "high",
    };
    const f = { kind: "chat" as const, capabilities: ["reasoning"], values, params, other: {} };
    expect(modelData({}, f, false)).toEqual({
      kind: "chat",
      capabilities: ["reasoning"],
      effort_levels: ["low", "high"],
      default_effort: "high",
    });
    const row = { kind: "chat", capabilities: ["reasoning"], effort_levels: ["low"] };
    const cleared = { ...f, params: { ...params, effort_levels: [], default_effort: null } };
    expect(modelData(row, cleared, true)).toEqual({ effort_levels: null });
  });
});

const alias = {
  id: "mal_1",
  slug: "smart",
  kind: "chat",
  description: null,
  usage_description: null,
  tags: [],
  requires: [],
  default_params: {},
  reserved: false,
  updated_at: null,
  mappings: [
    {
      env_id: "env_production",
      targets: [{ provider_id: "prv_oai", upstream_model: "gpt-6-luna", priority: 0, weight: 1 }],
      strategy: "priority_weighted",
      sticky: false,
      on_client_abort: "cancel",
      on_client_abort_when: null,
      total_timeout_ms: null,
      retry: { max_attempts: 2, retry_on: [] },
      response_cache: { enabled: false, ttl_s: 3600 },
      updated_at: null,
    },
  ],
};

describe("alias targets", () => {
  it("suggest the selected provider's catalog models, follow it in the placeholder and keep free text", async () => {
    const a = api({
      "ai_aliases.get": () => alias,
      "ai_providers.list": () => providers,
      "ai_catalog.list": catalog,
      "ai_aliases.set_targets": () => ({
        alias: "smart",
        mapping: alias.mappings[0],
        warnings: [],
      }),
    });
    const { findByLabelText, findByRole, getByRole, user } = renderRoute(`${BASE}/models/smart`, {
      api: a,
    });
    const first = await findByLabelText("Model of target 1");
    await user.click(first);
    const list = await findByRole("listbox");
    expect(within(list).getByText("gpt-6-luna")).toBeTruthy();
    expect(within(list).getByText("400K")).toBeTruthy();
    expect(within(list).queryByText("tencent/hy4-flash")).toBeNull();
    await user.keyboard("{Escape}");
    // a field holding a model neither queries for it closed nor narrows its popup to it
    expect(sent(a, "ai_catalog.list").some((i) => i.q === "gpt-6-luna")).toBe(false);

    await user.click(getByRole("button", { name: "Add target" }));
    const second = await findByLabelText("Model of target 2");
    // the new row starts on the first provider: its example comes from that provider's catalog
    await waitFor(() => expect(second.getAttribute("placeholder")).toBe("gpt-6-luna"));
    await user.click(getByRole("combobox", { name: "Provider of target 2" }));
    await user.click(await findByRole("option", { name: "crossmodel" }));
    await waitFor(() => expect(second.getAttribute("placeholder")).toBe("tencent/hy4-flash"));
    expect(
      sent(a, "ai_catalog.list").some(
        (i) => i.provider_id === "prv_cm" && i.env_id === "env_production",
      ),
    ).toBe(true);

    await user.type(second, "my-own-model");
    await user.keyboard("{Escape}");
    await user.click(getByRole("button", { name: "Save Production targets" }));
    await waitFor(() => expect(sent(a, "ai_aliases.set_targets")).toHaveLength(1));
    expect(sent(a, "ai_aliases.set_targets")[0].targets).toMatchObject([
      { provider_id: "prv_oai", upstream_model: "gpt-6-luna" },
      { provider_id: "prv_cm", upstream_model: "my-own-model" },
    ]);
  });
});

describe("/ai/catalog models", () => {
  it("adds a model with ai_catalog.override; optional fields wait behind chips", async () => {
    const a = api({
      "ai_providers.list": () => providers,
      "ai_catalog.list": catalog,
      "ai_catalog.override": (i) => ({ ...i, updated_at: null }),
    });
    const { findByRole, getByRole, getByLabelText, user } = renderRoute(`${BASE}/catalog`, {
      api: a,
    });
    await user.click(await findByRole("button", { name: "Add model" }));
    const sheet = await findByRole("dialog");
    await user.click(within(sheet).getByRole("combobox", { name: "Provider" }));
    await user.click(await findByRole("option", { name: "openai" }));
    await user.type(getByLabelText("Model id"), "llama-4-local");
    await user.keyboard("{Escape}");
    await user.type(within(sheet).getByRole("textbox", { name: "Input $ / 1M" }), "0.5");
    await user.type(within(sheet).getByRole("textbox", { name: "Context window" }), "131072");
    expect(within(sheet).queryByRole("textbox", { name: "Release date" })).toBeNull();
    await user.click(within(sheet).getByRole("button", { name: "Add Release date" }));
    await user.type(within(sheet).getByRole("textbox", { name: "Release date" }), "2026-11");
    await user.click(getByRole("button", { name: "Save" }));
    await waitFor(() => expect(sent(a, "ai_catalog.override")).toHaveLength(1));
    expect(sent(a, "ai_catalog.override")[0]).toEqual({
      project_id: "prj_app",
      provider_id: "prv_oai",
      upstream_model: "llama-4-local",
      data: {
        kind: "chat",
        capabilities: [],
        price_input: 500_000,
        context_window: 131_072,
        release_date: "2026-11",
      },
    });
  });

  it("edits a model with only its changed fields; removing a model declared only here asks first", async () => {
    const a = api({
      "ai_providers.list": () => providers,
      "ai_catalog.list": catalog,
      "ai_catalog.override": (i) => ({ ...i, updated_at: null }),
    });
    const { findByRole, findByText, getByRole, user } = renderRoute(`${BASE}/catalog`, { api: a });
    await findByText("crossmodel/tencent/hy4-flash");
    await user.click(getByRole("button", { name: "Actions for crossmodel/tencent/hy4-flash" }));
    await user.click(await findByRole("menuitem", { name: "Remove" }));
    const confirm = await findByRole("alertdialog");
    expect(sent(a, "ai_catalog.override")).toHaveLength(0);
    await user.click(within(confirm).getByRole("button", { name: "Remove" }));
    await waitFor(() =>
      expect(sent(a, "ai_catalog.override")[0]).toEqual({
        project_id: "prj_app",
        provider_id: "prv_cm",
        upstream_model: "tencent/hy4-flash",
        reset: true,
      }),
    );

    await user.click(getByRole("button", { name: "Actions for crossmodel/tencent/hy4-flash" }));
    await user.click(await findByRole("menuitem", { name: "Edit" }));
    const sheet = await findByRole("dialog");
    const output = within(sheet).getByRole("textbox", { name: "Output $ / 1M" });
    expect((output as HTMLInputElement).value).toBe("0.32");
    await user.clear(output);
    await user.type(output, "0.4");
    await user.click(within(sheet).getByRole("button", { name: "Save" }));
    await waitFor(() => expect(sent(a, "ai_catalog.override")).toHaveLength(2));
    expect(sent(a, "ai_catalog.override")[1]).toEqual({
      project_id: "prj_app",
      provider_id: "prv_cm",
      upstream_model: "tencent/hy4-flash",
      data: { price_output: 400_000 },
      merge: true,
    });
  });

  it("warns when a new model's id already has an override", async () => {
    const a = api({
      "ai_providers.list": () => providers,
      "ai_catalog.list": catalog,
    });
    const { findByRole, findByText, getByLabelText, user } = renderRoute(`${BASE}/catalog`, {
      api: a,
    });
    await user.click(await findByRole("button", { name: "Add model" }));
    const sheet = await findByRole("dialog");
    await user.click(within(sheet).getByRole("combobox", { name: "Provider" }));
    await user.click(await findByRole("option", { name: "crossmodel" }));
    await user.type(getByLabelText("Model id"), "tencent/hy4-flash");
    await user.keyboard("{Escape}");
    expect(
      await findByText("Already overridden here; saving replaces that override."),
    ).toBeTruthy();
  });

  it("imports a models.dev provider: dry-run preview, prefix and conflict choices, then Add", async () => {
    const plan = (i: OpInput) => {
      const keep = i.keep_prefix !== false;
      const ow = i.on_conflict === "overwrite";
      const id = (s: string) => (keep ? s : s.split("/").slice(1).join("/"));
      return {
        source: "crossmodel",
        provider_id: i.provider_id,
        dry_run: i.dry_run,
        added: ow ? 1 : 1,
        overwritten: ow ? 1 : 0,
        skipped: ow ? 0 : 1,
        models: [
          {
            upstream_model: id("tencent/hy3"),
            source_model: "tencent/hy3",
            status: "add",
            existing: null,
            data: {
              kind: "chat",
              context_window: 262_144,
              price_input: 160_000,
              price_output: 640_000,
            },
          },
          {
            upstream_model: id("tencent/hy4-flash"),
            source_model: "tencent/hy4-flash",
            status: ow ? "overwrite" : "skip",
            existing: "override",
            data: { kind: "chat", price_input: 80_000, price_output: 320_000 },
          },
        ],
      };
    };
    const a = api({
      "ai_providers.list": () => providers,
      "ai_catalog.list": catalog,
      "ai_catalog.import_sources": () => ({
        providers: [
          { id: "anthropic", name: "Anthropic", api: null, doc: null, models: 12 },
          {
            id: "crossmodel",
            name: "CrossModel",
            api: "https://api.crossmodel.ai/v1",
            doc: null,
            models: 76,
          },
        ],
        next: null,
      }),
      "ai_catalog.import": plan,
    });
    const { findByRole, findByText, getByRole, user } = renderRoute(`${BASE}/catalog`, { api: a });
    await user.click(await findByRole("button", { name: "Add models to provider" }));
    const dialog = await findByRole("dialog");
    await user.click(within(dialog).getByRole("combobox", { name: "From models.dev" }));
    await user.keyboard("cross");
    await user.click(await findByRole("option", { name: /CrossModel/ }));
    await user.click(within(dialog).getByRole("combobox", { name: "To provider" }));
    await user.click(await findByRole("option", { name: "crossmodel" }));

    const preview = await within(dialog).findByRole("list", { name: "Add models to provider" });
    expect(within(preview).getByText("tencent/hy3")).toBeTruthy();
    expect(within(preview).getByText("Exists")).toBeTruthy();
    expect(sent(a, "ai_catalog.import").at(-1)).toEqual({
      project_id: "prj_app",
      provider_id: "prv_cm",
      source: "crossmodel",
      keep_prefix: true,
      on_conflict: "skip",
      dry_run: true,
    });

    await user.click(within(dialog).getByRole("checkbox", { name: "Keep the tencent/ prefix" }));
    expect(await within(dialog).findByText("hy3")).toBeTruthy();
    await user.click(
      within(dialog).getByRole("checkbox", { name: "Overwrite the 1 already in the catalog" }),
    );
    expect(await within(dialog).findByText("Overwrites")).toBeTruthy();

    await user.click(getByRole("button", { name: "Add 2 models" }));
    await findByText("2 models added to crossmodel");
    expect(sent(a, "ai_catalog.import").find((i) => i.dry_run === false)).toEqual({
      project_id: "prj_app",
      provider_id: "prv_cm",
      source: "crossmodel",
      keep_prefix: false,
      on_conflict: "overwrite",
      dry_run: false,
    });
  });
});
