import { readFileSync } from "node:fs";
import { fireEvent, waitFor, within } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import type { OpInput } from "@/lib/api";
import { BUILTIN_OPTIONS, type FeedbackSettings } from "@/lib/feedback";
import { resolve, snippets, valueFromLabel, withBuiltin } from "@/lib/widgets";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

const PERMS = ["feedback:read", "feedback:write", "compliance:read"];
const BASE = "/acme/app/production/settings/widgets";

const settings = (over: Partial<FeedbackSettings> = {}): FeedbackSettings => ({
  project_id: "prj_app",
  env_id: null,
  scope: "project",
  stored: {},
  effective: {
    sentiment_options: BUILTIN_OPTIONS,
    kinds: ["bug", "idea", "praise", "question", "other"],
    email_field: true,
    screenshots: true,
    consent_text: null,
    look: null,
    version: "v1",
  },
  source: "builtin",
  ...over,
});

function api(ops: Record<string, (i: OpInput) => unknown> = {}) {
  const o = org("acme", [project("app", [env("production", "production")], PERMS)]);
  o.permissions = ["keys:read", "keys:write"];
  return mockApi({
    requests: signedIn(me({ orgs: [o] })),
    ops: {
      "feedback_settings.get": (i) =>
        i.env_id ? settings({ env_id: String(i.env_id), scope: "env" }) : settings(),
      "feedback_settings.update": (i) => settings({ stored: i as FeedbackSettings["stored"] }),
      "consent_configs.get": () => ({ env_id: "env_production", banner: null }),
      "keys.list": () => ({
        keys: [
          {
            id: "key_1",
            kind: "pk",
            name: "web",
            display_prefix: "ket_pk_4fQ2",
            env_id: "env_production",
            revoked_at: null,
          },
        ],
        next: null,
      }),
      "keys.create": (i) => ({
        id: "key_2",
        kind: "pk",
        name: i.name,
        display_prefix: "ket_pk_9zzz",
        env_id: i.env_id,
        revoked_at: null,
        token: "ket_pk_9zzzFULLTOKEN",
      }),
      ...ops,
    },
  });
}

const callOf = (a: ReturnType<typeof api>, name: string) =>
  a.calls.filter((c) => c.name === name).at(-1)?.input as OpInput | undefined;

describe("widget studio helpers", () => {
  it("derives option values from labels", () => {
    expect(valueFromLabel("Very happy!")).toBe("very_happy");
    expect(valueFromLabel("Ça va")).toBe("ca_va");
    expect(valueFromLabel("42 things")).toBe("things");
    expect(valueFromLabel("🙂")).toBe("");
  });

  it("resolves a patch over the scope's values; a cleared key is inherited", () => {
    const project = withBuiltin({ kinds: ["bug"], look: { accent: "#ff0000" } });
    const env = resolve({ kinds: ["idea"], look: { radius: 2 } }, project, { look: null });
    expect(env.kinds).toEqual(["idea"]);
    expect(env.look).toEqual({ accent: "#ff0000" });
    expect(env.email_field).toBe(true);
  });

  it("builds snippets with the key, host and a pinned look", () => {
    const s = snippets({
      widget: "feedback",
      host: "https://ket.example.com",
      pk: "ket_pk_x",
      look: { accent: "#047857" },
    });
    expect(s.script).toContain('import { init } from "https://esm.sh/@ket/js@');
    // the pinned SDK version follows the packages, so the script tag never loads a stale one
    for (const p of ["sdk-js", "ui"]) {
      const { version } = JSON.parse(readFileSync(`../../packages/${p}/package.json`, "utf8"));
      expect(s.script).toContain(`@${version}`);
    }
    expect(s.npm).toContain('init("ket_pk_x", {');
    expect(s.npm).toContain('accent: "#047857"');
    expect(s.npm).toContain("feedback: { widget: { trigger: true, look: {");
    expect(s.react).toContain('<KetProvider apiKey="ket_pk_x"');
    expect(s.next).toContain("@ket/next/client");
    const crash = snippets({ widget: "crash", host: "h", pk: "k" });
    expect(crash.npm).toContain("crashDialog: true");
    const banner = snippets({ widget: "banner", host: "h", pk: "k" });
    expect(banner.npm).toContain('document.createElement("ket-consent-banner")');
    expect(banner.react).toContain("<ConsentBanner />");
  });
});

describe("widget studio (06 §3.6)", () => {
  it("edits the look and fields, previews the real widget and saves only what changed", async () => {
    const a = api();
    const { findByRole, getByRole, getByTestId, user } = renderRoute(BASE, { api: a });
    const editor = await findByRole("form", { name: "Widget settings" });
    // no env override yet: the project default is edited
    expect(getByRole("button", { name: "Project default" }).getAttribute("aria-pressed")).toBe(
      "true",
    );
    const accent = within(editor).getByRole("textbox", { name: "Accent" });
    await user.type(accent, "#047857");
    await user.click(within(editor).getByRole("button", { name: "Dark" }));
    // the real SDK widget renders in both preview frames, inert
    await waitFor(() =>
      expect(getByTestId("preview-light").querySelector("[data-ket-feedback]")).toBeTruthy(),
    );
    expect(getByTestId("preview-dark").hasAttribute("inert")).toBe(true);
    await user.click(getByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(callOf(a, "feedback_settings.update")).toEqual({
        project_id: "prj_app",
        look: { accent: "#047857", scheme: "dark" },
      }),
    );
  });

  it("a cleared text is dropped, kinds get labels per locale, a short hex expands", async () => {
    const a = api();
    const { findByRole, getByRole, user } = renderRoute(BASE, { api: a });
    const editor = await findByRole("form", { name: "Widget settings" });
    const title = within(editor).getByRole("textbox", { name: "Title" });
    await user.type(title, "Hi");
    await user.clear(title);
    await user.type(within(editor).getByRole("textbox", { name: "Kind: bug" }), "Defect");
    await user.type(within(editor).getByRole("textbox", { name: "Accent" }), "#fff");
    await user.click(getByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(callOf(a, "feedback_settings.update")).toEqual({
        project_id: "prj_app",
        look: { accent: "#ffffff", strings: { en: { kinds: { bug: "Defect" } } } },
      }),
    );
  });

  it("adds a kind from typed text and a sentiment option whose value follows its label", async () => {
    const a = api();
    const { findByRole, getByRole, user } = renderRoute(BASE, { api: a });
    await findByRole("form", { name: "Widget settings" });
    const add = getByRole("textbox", { name: "Add to Kinds" });
    await user.type(add, "Feature request{Enter}");
    const kinds = getByRole("group", { name: "Kinds" });
    expect(
      within(kinds).getByRole("button", { name: "Feature request (feature_request)" }),
    ).toBeTruthy();
    // Delete on a chip removes it
    within(kinds).getByRole("button", { name: "Other (other)" }).focus();
    await user.keyboard("{Delete}");
    const options = getByRole("group", { name: "Sentiment options" });
    await user.click(within(options).getByRole("button", { name: "Add option" }));
    await user.type(
      within(options).getByRole("textbox", { name: "Label of option 4" }),
      "Very happy",
    );
    expect(
      within(options).getByRole("button", { name: /Value of option 4: very_happy/ }),
    ).toBeTruthy();
    // a stored option keeps its value when relabelled
    const first = within(options).getByRole("textbox", { name: "Label of option 1" });
    await user.clear(first);
    await user.type(first, "Sad");
    // the handle moves option 4 up with the keyboard
    within(options).getByRole("button", { name: "Move option 4" }).focus();
    await user.keyboard("{ArrowUp}");
    await user.click(getByRole("button", { name: "Save" }));
    await waitFor(() => expect(callOf(a, "feedback_settings.update")).toBeTruthy());
    const sent = callOf(a, "feedback_settings.update") as {
      kinds: string[];
      sentiment_options: { value: string; label: string; score: number }[];
    };
    expect(sent.kinds).toEqual(["bug", "idea", "praise", "question", "feature_request"]);
    expect(sent.sentiment_options.map((o) => [o.value, o.label])).toEqual([
      ["negative", "Sad"],
      ["neutral", "Neutral"],
      ["very_happy", "Very happy"],
      ["positive", "Positive"],
    ]);
  });

  it("moves a score with the keyboard, locale-safe", async () => {
    const a = api();
    const { findByRole, getByRole, user } = renderRoute(BASE, { api: a });
    await findByRole("form", { name: "Widget settings" });
    const options = getByRole("group", { name: "Sentiment options" });
    // Base UI's visually hidden range input (happy-dom has no accessible name for it)
    const score = options.querySelector('input[aria-label="Score of option 2"]') as HTMLElement;
    fireEvent.keyDown(score, { key: "ArrowRight" });
    expect(within(options).getByText("0.55")).toBeTruthy();
    await user.click(getByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(
        (callOf(a, "feedback_settings.update") as { sentiment_options: { score: number }[] })
          .sentiment_options[1].score,
      ).toBe(0.55),
    );
  });

  it("says what the env inherits and returns an override to the project default", async () => {
    const a = api({
      "feedback_settings.get": (i) =>
        i.env_id
          ? settings({
              env_id: "env_production",
              scope: "env",
              stored: { look: { radius: 4 } },
              effective: { ...settings().effective, look: { radius: 4 } },
            })
          : settings(),
    });
    const { findByRole, findByText, getAllByRole, getByRole, user } = renderRoute(BASE, { api: a });
    await findByRole("form", { name: "Widget settings" });
    expect(getByRole("button", { name: "Production" }).getAttribute("aria-pressed")).toBe("true");
    expect(
      await findByText(/Inherited from the project default: Kinds, Sentiment options/),
    ).toBeTruthy();
    await user.click(getAllByRole("button", { name: "Use project default" })[0]);
    await user.click(getByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(callOf(a, "feedback_settings.update")).toEqual({
        project_id: "prj_app",
        env_id: "env_production",
        look: null,
      }),
    );
  });

  it("gets code with a new public key and the pinned look", async () => {
    const a = api({
      "feedback_settings.get": (i) =>
        settings({
          ...(i.env_id ? { env_id: "env_production", scope: "env" as const } : {}),
          effective: { ...settings().effective, look: { accent: "#047857" } },
        }),
    });
    const { findByRole, user } = renderRoute(BASE, { api: a });
    await user.click(await findByRole("button", { name: "Get code" }));
    const dialog = await findByRole("dialog", { name: "Get code" });
    const script = await within(dialog).findByRole("figure", { name: "Script tag" });
    await waitFor(() => expect(script.textContent).toContain('init("ket_pk_4fQ2…"'));
    expect(script.textContent).not.toContain("#047857");
    await user.click(within(dialog).getByRole("switch", { name: "Pin the look in code" }));
    expect(script.textContent).toContain('accent: "#047857"');
    await user.click(within(dialog).getByRole("button", { name: "New public key" }));
    await waitFor(() => expect(script.textContent).toContain('init("ket_pk_9zzzFULLTOKEN"'));
    expect(callOf(a, "keys.create")).toEqual({
      org_id: "org_acme",
      kind: "pk",
      env_id: "env_production",
      name: "Widgets · Production",
    });
  });
});
