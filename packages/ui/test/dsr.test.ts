import { readFileSync } from "node:fs";
import { join } from "node:path";
import { afterEach, beforeEach, expect, test, vi } from "vitest";
// @ts-expect-error a plain node script without types
import { files, OUT } from "../scripts/dsr.mjs";
import { check } from "../src/dsr/check.ts";
import { createDataRequestForm } from "../src/dsr/index.ts";
import { SPRING_GENTLE, SPRING_SNAPPY } from "../src/dsr/styles.ts";
import { derive } from "../src/look.ts";

// the answers of a real server (server/test/ket_web/data_request_pages_test.exs)
type Recording = { name: string; headers: Record<string, string>; body: string };
const recordings = JSON.parse(
  readFileSync(join(import.meta.dirname, "../../../apps/web/e2e/dsr/pages.json"), "utf8"),
) as Recording[];
const recorded = (name: string) => recordings.find((r) => r.name === name) as Recording;
const URL_ = "https://ket.example.com/p/v1/dsr/acme/app/privacy";

let calls: { url: string; body: FormData | undefined }[];
let answer: (url: string) => Response;
const reply = (status: number, body: unknown) => new Response(JSON.stringify(body), { status });

beforeEach(() => {
  calls = [];
  answer = () => reply(500, {});
  vi.stubGlobal(
    "fetch",
    vi.fn(async (url: string, init?: RequestInit) => {
      calls.push({ url, body: init?.body as FormData | undefined });
      if (!url.includes(".json")) return answer(url);
      const r = recorded(url.includes("user=1") ? "widget user" : "widget");
      return new Response(r.body, { status: 200, headers: r.headers });
    }),
  );
  document.body.innerHTML = '<main id="at"></main><a id="go" href="#">Privacy</a>';
});
afterEach(() => vi.unstubAllGlobals());

const shadow = () => document.querySelector("[data-ket-dsr]")?.shadowRoot as ShadowRoot;
const form = () => shadow().querySelector("form") as HTMLFormElement;
const ready = () => vi.waitFor(() => expect(form()).not.toBeNull());
const get = <T extends HTMLElement>(sel: string) => shadow().querySelector(sel) as T;
const submit = () => form().dispatchEvent(new Event("submit", { cancelable: true }));
function fill(email = "a@example.com") {
  get<HTMLInputElement>("#t-access input").checked = true;
  get<HTMLInputElement>("#i-email").value = email;
}

test("the committed browser files are current and the springs are the shared ones", async () => {
  for (const [name, text] of Object.entries((await files()) as Record<string, string>))
    expect(readFileSync(join(OUT, name), "utf8"), `run pnpm --filter @ket/ui dsr (${name})`).toBe(
      text,
    );
  const tokens = readFileSync(join(import.meta.dirname, "../styles/tokens.css"), "utf8");
  expect(tokens).toContain(SPRING_SNAPPY);
  expect(tokens).toContain(SPRING_GENTLE);
});

test("the color vectors the server's port is checked against are current", () => {
  const vectors = JSON.parse(readFileSync(join(import.meta.dirname, "look-vectors.json"), "utf8"));
  for (const v of vectors)
    expect({ light: derive(v.look, false), dark: derive(v.look, true) }).toEqual({
      light: v.light,
      dark: v.dark,
    });
});

test("inline: shows the server's form, checks it, sends it and offers the email again", async () => {
  const onSubmit = vi.fn();
  const w = createDataRequestForm({ url: `${URL_}/`, container: "#at", locale: "en", onSubmit });
  await ready();
  expect(calls[0].url).toBe(`${URL_}.json?html=1&lang=en`);
  expect(get<HTMLSelectElement>("#i-jurisdiction").value).toBe(
    recorded("widget").headers["ket-form-jurisdiction"],
  );

  submit();
  expect(calls).toHaveLength(1);
  expect([...shadow().querySelectorAll(".summary li")].map((li) => li.textContent)).toEqual([
    "What would you like to do? Choose one of the options.",
    "Email address: Fill in this field.",
  ]);
  expect(get("#i-email").getAttribute("aria-invalid")).toBe("true");
  get("#i-email").dispatchEvent(new Event("input", { bubbles: true }));
  expect(shadow().querySelector("#e-email")).toBeNull();

  fill();
  answer = () => reply(400, { details: { fields: { email: "invalid_email" } } });
  submit();
  await vi.waitFor(() => expect(get("#e-email")?.textContent).toBe("Enter a valid email address."));
  expect(shadow().querySelector("[aria-disabled]")).toBeNull();

  answer = () =>
    reply(202, { status: "check_email", submission: "dss_1", verify: "link", status_url: null });
  submit();
  submit();
  await vi.waitFor(() => expect(get(".note").textContent).toContain("Check your email"));
  expect(calls).toHaveLength(3);
  const sent = calls[2].body as FormData;
  expect(Object.fromEntries(sent)).toMatchObject({
    type: "access",
    "identity[email]": "a@example.com",
    source: "widget",
    website: "",
    form_token: recorded("widget").headers["ket-form-token"],
  });
  expect(sent.has("user_token")).toBe(false);
  expect(onSubmit).toHaveBeenCalledWith({ status: "check_email", submission: "dss_1" });

  get<HTMLButtonElement>(".ghost").click();
  await vi.waitFor(() => expect(get(".hint").textContent).toContain("We sent it again."));
  expect(calls[3].url).toBe(`${URL_}/resend`);
  w.destroy();
  expect(document.querySelector("[data-ket-dsr]")).toBeNull();
});

test("a user token says who asks: no id, no address needed, and the status at the end", async () => {
  createDataRequestForm({ url: URL_, container: "#at", userToken: async () => "jwt" });
  await ready();
  expect(get("#f-email").dataset.need).toBe("");
  get<HTMLInputElement>("#t-access input").checked = true;
  answer = () =>
    reply(202, {
      status: "received",
      submission: "dss_1",
      verify: null,
      status_url: "https://ket.example.com/p/v1/dsr/status/x",
    });
  submit();
  await vi.waitFor(() => expect(get(".note strong")).not.toBeNull());
  expect(calls[1].body?.get("user_token")).toBe("jwt");
  expect(get<HTMLAnchorElement>("p a").href).toMatch(/\/status\/x$/);
});

test("a stale form is loaded again with what was typed; a code is asked for in place", async () => {
  createDataRequestForm({ url: URL_, container: "#at" });
  await ready();
  fill();
  answer = () => reply(400, { details: { reason: "form_token", form_token: "back-dated" } });
  submit();
  await vi.waitFor(() => expect(get(".summary").textContent).toContain("open for too long"));
  expect(get<HTMLInputElement>("#i-email").value).toBe("a@example.com");
  expect(get<HTMLInputElement>("#t-access input").checked).toBe(true);
  expect(form().querySelector<HTMLInputElement>("[name=form_token]")?.value).toBe("back-dated");

  answer = (url) =>
    url.endsWith("/verify")
      ? reply(400, {})
      : reply(202, {
          status: "check_email",
          submission: "dss_1",
          verify: "code",
          status_url: null,
        });
  submit();
  await vi.waitFor(() => expect(get("#i-code")).not.toBeNull());
  get<HTMLInputElement>("#i-code").value = "111111";
  submit();
  await vi.waitFor(() => expect(get("#e-code").textContent).toContain("wrong or has expired"));
  answer = () => reply(200, { status: "in_review", status_url: "https://ket.example.com/s" });
  submit();
  await vi.waitFor(() => expect(get(".note strong")).not.toBeNull());
  expect(Object.fromEntries(calls.at(-1)?.body as FormData)).toEqual({
    submission: "dss_1",
    code: "111111",
  });
});

test("a trigger opens the dialog; a form that cannot load says so and links to the page", async () => {
  const onOpen = vi.fn();
  const w = createDataRequestForm({ url: URL_, trigger: "#go", onOpen });
  expect(calls).toHaveLength(0);
  vi.mocked(fetch).mockRejectedValueOnce(new TypeError("offline"));
  (document.querySelector("#go") as HTMLElement).click();
  expect(onOpen).toHaveBeenCalledOnce();
  await vi.waitFor(() => expect(get("[role=alert]").textContent).toContain("could not be loaded"));
  expect(get<HTMLAnchorElement>(".actions a").href).toBe(URL_);
  get<HTMLButtonElement>(".ghost").click();
  await ready();
  expect(get<HTMLDialogElement>("dialog").open).toBe(true);
  get<HTMLButtonElement>(".x").click();
  expect(get<HTMLDialogElement>("dialog").open).toBe(false);
  w.destroy();
  (document.querySelector("#go") as HTMLElement).click();
  expect(onOpen).toHaveBeenCalledOnce();
});

test("a script that runs before <body> adds its dialog once the page is parsed", async () => {
  const body = document.body;
  body.remove();
  const w = createDataRequestForm({ url: URL_, trigger: "#go" });
  const gone = createDataRequestForm({ url: URL_, trigger: "#other" });
  w.open();
  gone.destroy();
  document.documentElement.append(body);
  document.dispatchEvent(new Event("DOMContentLoaded"));
  expect(document.querySelectorAll("[data-ket-dsr]")).toHaveLength(1);
  expect(get<HTMLDialogElement>("dialog").open).toBe(true);
  await ready();
  w.destroy();
});

test("files are checked before they are sent", async () => {
  createDataRequestForm({ url: URL_, container: "#at" });
  await ready();
  fill();
  get<HTMLInputElement>("#t-access input").checked = false;
  get<HTMLInputElement>("#t-erase input").checked = true;
  const input = get<HTMLInputElement>("#i-proof");
  const wrong = (list: unknown[]) => {
    Object.defineProperty(input, "files", { value: list, configurable: true });
    return check(form()).proof;
  };
  const pdf = { type: "application/pdf", size: 10 };
  expect(wrong([])).toBeUndefined();
  expect(wrong([pdf])).toBeUndefined();
  expect(wrong([{ type: "text/html", size: 10 }])).toBe("file_type");
  expect(wrong([{ ...pdf, size: 1e9 }])).toBe("file_size");
  expect(wrong([pdf, pdf, pdf, pdf])).toBe("file_count");
});
