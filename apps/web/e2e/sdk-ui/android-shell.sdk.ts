// The Android SDK's shell page (19 §7.7, roadmap #381) in Chromium, the engine of Android's WebView: served under
// /u/v1/<pk>/ as KetUiHost loads it, with a stand-in for the `KetBridge` @JavascriptInterface that answers like the
// SDK's UiSession. It mounts the same chunks as the web (the banner and the survey share the kit runtime chunk,
// preloaded with SRI), renders strings and env, round-trips actions, applies updates and unmounts on close.
import { expect, type Page, test } from "@playwright/test";

type Desc = {
  id: string;
  js: string;
  css: string;
  pre: [string, string][];
  str?: [string, string];
};
type Msg = { t: string; name?: string; id?: number };
type HostWindow = { __msgs: Msg[]; __ketUi(m: unknown): Promise<void> };

const PK = "ket_pk_fixture";

async function initFor(
  page: Page,
  ket: string,
  slot: string,
  props: Record<string, unknown>,
  actions: string[],
) {
  const base = `${ket}/u/v1/${PK}/`;
  const ev = await (await page.request.post(`${ket}/f/v1/evaluate`, { data: {} })).json();
  const d = ev.ui[slot] as Desc;
  const css = await (await page.request.get(base + d.css)).text();
  const strings = d.str ? await (await page.request.get(base + d.str[0])).json() : {};
  return {
    t: "ket-ui:init",
    base,
    pre: d.pre,
    js: d.js,
    css,
    strings,
    look: {
      light: { accent: "#047857" },
      dark: {},
      scheme: "light",
      radius: 12,
      font: "system-ui",
    },
    env: {
      locale: "en",
      dir: "ltr",
      scheme: "light",
      reducedMotion: false,
      device: "mobile",
      platform: "android",
      fontScale: 1.3,
    },
    props,
    actions,
    modal: false,
    id: d.id,
  };
}

// the SDK side of the bridge: init on ready, a result for every action, close after the closing ones
async function host(page: Page, init: unknown, closeOn: string[]) {
  await page.addInitScript(
    ([i, close]) => {
      const w = window as unknown as HostWindow & { KetBridge: { post(s: string): void } };
      w.__msgs = [];
      w.KetBridge = {
        post(s) {
          const m = JSON.parse(s) as Msg;
          w.__msgs.push(m);
          if (m.t === "ket-ui:ready") void w.__ketUi(i);
          if (m.t === "ket-ui:action")
            void w
              .__ketUi({ t: "ket-ui:result", id: m.id, ok: true, value: null })
              .then(() =>
                (close as string[]).includes(m.name ?? "")
                  ? w.__ketUi({ t: "ket-ui:close" })
                  : undefined,
              );
        },
      };
    },
    [init, closeOn] as const,
  );
}

const msgs = (page: Page) =>
  page.evaluate(() =>
    (window as unknown as HostWindow).__msgs.map((m) => (m.name ? `${m.t}:${m.name}` : m.t)),
  );

test("the shell page renders the banner from the shared chunks and answers actions over the bridge", async ({
  page,
  baseURL,
}) => {
  const ket = (baseURL ?? "").replace("localhost", "127.0.0.1");
  await host(
    page,
    await initFor(page, ket, "consent_banner", { purposes: [] }, [
      "grantAll",
      "denyAll",
      "dismiss",
    ]),
    ["grantAll", "denyAll"],
  );
  const errors: string[] = [];
  page.on("pageerror", (e) => errors.push(e.message));
  await page.goto(`${ket}/u/v1/${PK}/__android_shell.html`);
  await expect(page.getByTestId("custom-banner")).toContainText("We use cookies");
  await expect.poll(() => msgs(page)).toEqual(["ket-ui:ready", "ket-ui:mounted"]);
  await page.getByRole("button", { name: "Accept" }).click();
  await expect(page.getByTestId("custom-banner")).toHaveCount(0);
  await expect
    .poll(() => msgs(page))
    .toEqual(["ket-ui:ready", "ket-ui:mounted", "ket-ui:action:grantAll", "ket-ui:closed"]);
  expect(errors).toEqual([]);
});

test("the shell page mounts the survey, applies updates and reports a failed import", async ({
  page,
  baseURL,
}) => {
  const ket = (baseURL ?? "").replace("localhost", "127.0.0.1");
  const init = await initFor(page, ket, "survey", { step: 2, survey: { id: "srv_1" } }, [
    "submit",
    "dismiss",
  ]);
  await host(page, init, ["submit"]);
  await page.goto(`${ket}/u/v1/${PK}/__android_shell.html`);
  await expect(page.getByTestId("custom-survey")).toHaveText("Custom survey 2");
  await page.evaluate(() =>
    (window as unknown as HostWindow).__ketUi({ t: "ket-ui:update", props: { step: 3 } }),
  );
  await expect(page.getByTestId("custom-survey")).toHaveText("Custom survey 3");

  // a file that fails SRI: the page reports the failure and the SDK shows the built-in UI
  const page2 = await page.context().newPage();
  await host(page2, { ...init, pre: init.pre.map(([f]) => [f, "sha384-AAAA"]) }, []);
  await page2.goto(`${ket}/u/v1/${PK}/__android_shell.html`);
  await expect.poll(() => msgs(page2)).toEqual(["ket-ui:ready", "ket-ui:failed"]);
  await page2.close();
});
