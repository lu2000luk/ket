import { waitFor, within } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import type { OpInput } from "@/lib/api";
import {
  crumbTime,
  exceptionChain,
  formatBytes,
  frameLocation,
  framesNewestFirst,
  type Occurrence,
  title,
} from "@/lib/crashes";
import { parseCrashSearch } from "@/routes/$org.$project.$env.crashes.index";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

const PERMS = ["crashes:read", "crashes:admin", "events:read"];

function member(perms = PERMS, orgPerms = ["instance:read"]) {
  const o = org("acme", [project("app", [env("production", "production")], perms)]);
  return me({ orgs: [{ ...o, permissions: orgPerms }] });
}

const occ = (id: string, extra: Partial<Occurrence> = {}): Occurrence => ({
  id,
  ts: "2026-11-20T10:00:00.123Z",
  received_at: "2026-11-20T10:00:01.000Z",
  release: "web@1.4.2",
  platform: "javascript",
  level: "error",
  handled: true,
  exception_type: "TypeError",
  message: `boom ${id}`,
  os: "Windows",
  os_version: "11",
  device_model: "",
  app_version: "1.4.2",
  distinct_id: "user-42",
  user_id: "0193f1c2-0000-7000-8000-000000000001",
  session_id: "s1",
  identity_verified: false,
  ...extra,
});

const detail = {
  ...occ("c1", { handled: false, level: "fatal" }),
  payload: {
    event_id: "c1",
    exception: [
      { type: "Error", value: "inner cause", stacktrace: { frames: [{ function: "root" }] } },
      {
        type: "TypeError",
        value: "x is undefined",
        mechanism: { type: "onerror", handled: false },
        stacktrace: {
          frames: [
            { function: "libCall", filename: "node_modules/lib.js", lineno: 3, in_app: false },
            {
              function: "checkout",
              filename: "src/cart.ts",
              lineno: 42,
              colno: 7,
              in_app: true,
              pre_context: ["const a = 1;"],
              context_line: "x.y();",
              post_context: ["return a;"],
            },
          ],
        },
      },
    ],
    breadcrumbs: [
      {
        ts: 1763632799000,
        type: "http",
        category: "fetch",
        level: "info",
        message: "GET /api/cart 500",
      },
    ],
    contexts: { os: { name: "Windows", version: "11" } },
    tags: { route: "/checkout" },
    attachments: [
      {
        id: "att_1",
        name: "log.txt",
        content_type: "text/plain",
        attachment_type: "event.attachment",
        size: 2048,
      },
    ],
  },
};

function api(ops: Record<string, (i: OpInput) => unknown> = {}, m = member()) {
  return mockApi({
    requests: signedIn(m),
    ops: {
      "crashes.list": () => ({
        occurrences: [occ("c1"), occ("c2", { distinct_id: null })],
        next: null,
      }),
      "crashes.get": () => detail,
      "crash_settings.get": () => ({
        env_id: "env_production",
        attachment_max_bytes: 20 * 1024 * 1024,
        minidump_max_bytes: 100 * 1024 * 1024,
      }),
      "crashes.spool_status": () => ({
        nodes: [
          {
            node: "ket@10.0.0.5",
            used_bytes: 1024 * 1024,
            max_bytes: 5 * 1024 ** 3,
            files: 3,
            oldest_file_at: "2026-11-19T08:00:00Z",
            retention_s: 604_800,
          },
          { node: "ket@10.0.0.6", error: "timeout" },
        ],
      }),
      ...ops,
    },
  });
}

const BASE = "/acme/app/production";

describe("crash helpers", () => {
  it("orders the chain outermost first and frames crashing first", () => {
    expect(exceptionChain(detail.payload).map((e) => e.value)).toEqual([
      "x is undefined",
      "inner cause",
    ]);
    const frames = framesNewestFirst(detail.payload.exception[1].stacktrace);
    expect(frames.map((f) => f.function)).toEqual(["checkout", "libCall"]);
    expect(frameLocation(frames[0])).toBe("src/cart.ts:42:7");
    expect(frameLocation({ instruction_addr: "0x10" })).toBe("0x10");
  });

  it("formats bytes and titles", () => {
    expect(formatBytes(512)).toBe("512 B");
    expect(formatBytes(20 * 1024 * 1024)).toBe("20 MiB");
    expect(title({ exception_type: "", message: "" })).toBe("(no message)");
    expect(title({ exception_type: "E", message: "m" })).toBe("E: m");
  });

  it("formats breadcrumb times and survives out-of-range ones", () => {
    expect(crumbTime(9007199254740991)).toBeNull();
    expect(crumbTime(null)).toBeNull();
    expect(crumbTime(1763632799000)?.iso).toBe("2025-11-20T09:59:59.000Z");
  });

  it("drops invalid search params", () => {
    expect(
      parseCrashSearch({ level: "loud", from: "nope", release: "web@1", platform: "" }),
    ).toEqual({
      release: "web@1",
    });
  });
});

describe("crashes list (08 §2.5)", () => {
  it("lists occurrences with links and masks users without pii:read", async () => {
    const { findByRole } = renderRoute(`${BASE}/crashes`, { api: api() });
    const table = await findByRole("table", { name: "Crashes" });
    const link = within(table).getByRole("link", { name: "TypeError: boom c1" });
    expect(link.getAttribute("href")).toBe(`${BASE}/crashes/c1`);
    expect(within(table).getByText("hidden")).toBeTruthy();
  });

  it("sends URL filters to crashes.list and applies the form", async () => {
    const a = api();
    const { findByRole, user, router } = renderRoute(`${BASE}/crashes?level=fatal`, { api: a });
    await findByRole("table", { name: "Crashes" });
    expect(a.calls.find((c) => c.name === "crashes.list")?.input).toMatchObject({
      env_id: "env_production",
      level: "fatal",
      limit: 50,
    });
    await user.type(await findByRole("textbox", { name: "Release" }), "web@2.0.0");
    await user.click(await findByRole("button", { name: "Apply" }));
    await waitFor(() =>
      expect(router.state.location.search).toEqual({ level: "fatal", release: "web@2.0.0" }),
    );
    await waitFor(() =>
      expect(a.calls.some((c) => (c.input as OpInput)?.release === "web@2.0.0")).toBe(true),
    );
  });

  it("loads the next page with the cursor", async () => {
    const a = api({
      "crashes.list": (i) =>
        i.after === "cur1"
          ? { occurrences: [occ("c3")], next: null }
          : { occurrences: [occ("c1")], next: "cur1" },
    });
    const { findByRole, findByText, user } = renderRoute(`${BASE}/crashes`, { api: a });
    await user.click(await findByRole("button", { name: "Load more" }));
    expect(await findByText("TypeError: boom c3")).toBeTruthy();
    expect(await findByText("2 shown")).toBeTruthy();
  });

  it("keeps loaded rows when the next page fails", async () => {
    const a = api({
      "crashes.list": (i) => {
        if (i.after === "cur1") throw new Error("clickhouse timeout");
        return { occurrences: [occ("c1")], next: "cur1" };
      },
    });
    const { findByRole, findByText, getByText, user } = renderRoute(`${BASE}/crashes`, {
      api: a,
    });
    await user.click(await findByRole("button", { name: "Load more" }));
    expect(await findByText("clickhouse timeout")).toBeTruthy();
    expect(getByText("TypeError: boom c1")).toBeTruthy();
  });

  it("keeps an unknown platform from the URL selectable", async () => {
    const { findByRole } = renderRoute(`${BASE}/crashes?platform=unity`, { api: api() });
    expect((await findByRole("combobox", { name: "Platform" })).textContent).toContain("unity");
  });

  it("returns from a crash to the same filters", async () => {
    const { findByRole, user, router } = renderRoute(`${BASE}/crashes?level=fatal`, {
      api: api(),
    });
    await user.click(await findByRole("link", { name: "TypeError: boom c1" }));
    const back = await findByRole("link", { name: "All crashes" });
    expect(back.getAttribute("href")).toBe(`${BASE}/crashes?level=fatal`);
    await user.click(back);
    await waitFor(() => expect(router.state.location.search).toEqual({ level: "fatal" }));
  });

  it("shows an empty state", async () => {
    const { findByText } = renderRoute(`${BASE}/crashes`, {
      api: api({ "crashes.list": () => ({ occurrences: [], next: null }) }),
    });
    expect(await findByText("No crashes")).toBeTruthy();
  });

  it("is hidden and closed without crashes:read", async () => {
    const { findByText, findByRole } = renderRoute(`${BASE}/crashes`, {
      api: api({}, member(["events:read"])),
    });
    expect(await findByText("No access")).toBeTruthy();
    const nav = await findByRole("navigation", { name: "Main" });
    expect(within(nav).queryByRole("link", { name: "Crashes" })).toBeNull();
  });

  it("is in the sidebar with crashes:read", async () => {
    const { findByRole } = renderRoute(`${BASE}/crashes`, { api: api() });
    const nav = await findByRole("navigation", { name: "Main" });
    expect(within(nav).getByRole("link", { name: "Crashes" }).getAttribute("href")).toBe(
      `${BASE}/crashes`,
    );
  });
});

describe("crash detail", () => {
  it("shows the chain, app frames and source context", async () => {
    const a = api();
    const { findByRole, getByRole, queryByText, user } = renderRoute(`${BASE}/crashes/c1`, {
      api: a,
    });
    expect(await findByRole("heading", { name: "TypeError: boom c1" })).toBeTruthy();
    expect(a.calls.find((c) => c.name === "crashes.get")?.input).toEqual({
      env_id: "env_production",
      id: "c1",
    });
    expect(getByRole("heading", { name: /TypeError: x is undefined/ })).toBeTruthy();
    expect(getByRole("heading", { name: "Error: inner cause" })).toBeTruthy();
    const outer = getByRole("region", { name: "TypeError: x is undefined" });
    // app frames only by default: the library frame is hidden
    expect(within(outer).queryByText("libCall")).toBeNull();
    expect(within(outer).getByText("1 library frame hidden")).toBeTruthy();
    expect(within(outer).getByText("2 frames")).toBeTruthy();
    await user.click(within(outer).getByRole("button", { name: /checkout/ }));
    expect(await within(outer).findByText("x.y();")).toBeTruthy();
    // the open frame stays open when the filter changes
    await user.click(within(outer).getByRole("switch", { name: "Only app frames" }));
    expect(within(outer).getByText("libCall")).toBeTruthy();
    expect(within(outer).getByText("x.y();")).toBeTruthy();
    expect(within(outer).getByTitle("node_modules/lib.js:3")).toBeTruthy();
    expect(queryByText("unhandled")).toBeTruthy();
  });

  it("lists breadcrumbs, context and attachments", async () => {
    const { findByRole, user } = renderRoute(`${BASE}/crashes/c1`, { api: api() });
    await user.click(await findByRole("tab", { name: /Breadcrumbs/ }));
    const crumbs = await findByRole("table", { name: "Breadcrumbs" });
    expect(within(crumbs).getByText("GET /api/cart 500")).toBeTruthy();
    await user.click(await findByRole("tab", { name: /Context/ }));
    const tags = await findByRole("table", { name: "Tags" });
    expect(within(tags).getByText("/checkout")).toBeTruthy();
    await user.click(await findByRole("tab", { name: /Attachments/ }));
    const att = await findByRole("table", { name: "Attachments" });
    expect(within(att).getByText("log.txt")).toBeTruthy();
    expect(within(att).getByText("2 KiB")).toBeTruthy();
  });

  it("survives worst-case payloads", async () => {
    const bad = {
      ...detail,
      payload: {
        ...detail.payload,
        breadcrumbs: [{ ts: 9007199254740991, message: "far future" }],
        extra: { token: "x".repeat(500) },
      },
    };
    const { findByRole, findByText, user } = renderRoute(`${BASE}/crashes/c1`, {
      api: api({ "crashes.get": () => bad }),
    });
    await user.click(await findByRole("tab", { name: /Breadcrumbs/ }));
    expect(await findByText("far future")).toBeTruthy();
    await user.click(await findByRole("tab", { name: /Context/ }));
    expect(await findByRole("heading", { name: "Extra" })).toBeTruthy();
  });

  it("renders a crash without a payload", async () => {
    const { findByRole, findByText } = renderRoute(`${BASE}/crashes/c1`, {
      api: api({ "crashes.get": () => ({ ...detail, payload: undefined }) }),
    });
    expect(await findByRole("heading", { name: "TypeError: boom c1" })).toBeTruthy();
    expect(await findByText("This crash has no exception or thread stack.")).toBeTruthy();
  });

  it("hides Copy JSON where the Clipboard API is missing", async () => {
    const { findByRole, queryByRole, user } = renderRoute(`${BASE}/crashes/c1`, { api: api() });
    const tab = await findByRole("tab", { name: "Raw event" });
    const had = Object.getOwnPropertyDescriptor(navigator, "clipboard");
    Object.defineProperty(navigator, "clipboard", { value: undefined, configurable: true });
    try {
      await user.click(tab);
      expect(await findByRole("region", { name: "Raw event" })).toBeTruthy();
      expect(queryByRole("button", { name: "Copy JSON" })).toBeNull();
    } finally {
      if (had) Object.defineProperty(navigator, "clipboard", had);
      else delete (navigator as { clipboard?: unknown }).clipboard;
    }
  });

  it("answers a missing crash with the error", async () => {
    const { findByText } = renderRoute(`${BASE}/crashes/nope`, {
      api: api({
        "crashes.get": () => {
          throw new Error("no such crash");
        },
      }),
    });
    expect(await findByText("no such crash")).toBeTruthy();
  });
});

describe("crash settings", () => {
  it("edits the limits in MiB and saves bytes", async () => {
    const a = api({
      "crash_settings.update": (i) => ({
        env_id: "env_production",
        attachment_max_bytes: i.attachment_max_bytes,
        minidump_max_bytes: i.minidump_max_bytes,
      }),
    });
    const { findByRole, findAllByRole, user } = renderRoute(`${BASE}/settings/crashes`, { api: a });
    const input = await findByRole("spinbutton", { name: "Largest attachment (MiB)" });
    expect((input as HTMLInputElement).value).toBe("20");
    await user.clear(input);
    await user.type(input, "50");
    // the first Save is the limits form's (the crash.report filter has its own)
    await user.click((await findAllByRole("button", { name: "Save" }))[0]);
    await waitFor(() =>
      expect(a.calls.find((c) => c.name === "crash_settings.update")?.input).toEqual({
        env_id: "env_production",
        attachment_max_bytes: 50 * 1024 * 1024,
        minidump_max_bytes: 100 * 1024 * 1024,
      }),
    );
  });

  it("is read-only without crashes:admin and shows the spool to instance readers", async () => {
    const { findByRole, findByText, queryByRole } = renderRoute(`${BASE}/settings/crashes`, {
      api: api({}, member(["crashes:read"])),
    });
    const input = await findByRole("spinbutton", { name: "Largest attachment (MiB)" });
    expect((input as HTMLInputElement).disabled).toBe(true);
    expect(queryByRole("button", { name: "Save" })).toBeNull();
    const spool = await findByRole("table", { name: "Attachment spool" });
    expect(within(spool).getByText("ket@10.0.0.5")).toBeTruthy();
    expect(within(spool).getByText("1 MiB of 5 GiB")).toBeTruthy();
    expect(within(spool).getByText("7 days")).toBeTruthy();
    expect(await findByText("did not answer: timeout")).toBeTruthy();
  });

  it("keeps the spool table when a refresh fails", async () => {
    let calls = 0;
    const { findByRole, findByText, user } = renderRoute(`${BASE}/settings/crashes`, {
      api: api({
        "crashes.spool_status": () => {
          calls += 1;
          if (calls > 1) throw new Error("node down");
          return { nodes: [{ node: "ket@10.0.0.5", used_bytes: 0, max_bytes: 1, files: 0 }] };
        },
      }),
    });
    const spool = await findByRole("table", { name: "Attachment spool" });
    await user.click(await findByRole("button", { name: "Refresh" }));
    expect(await findByText("node down")).toBeTruthy();
    expect(within(spool).getByText("ket@10.0.0.5")).toBeTruthy();
  });

  it("hides the spool without instance:read", async () => {
    const a = api({}, member(PERMS, []));
    const { findByRole, queryByText } = renderRoute(`${BASE}/settings/crashes`, { api: a });
    await findByRole("spinbutton", { name: "Largest attachment (MiB)" });
    expect(queryByText("Attachment spool")).toBeNull();
    expect(a.calls.some((c) => c.name === "crashes.spool_status")).toBe(false);
  });
});
