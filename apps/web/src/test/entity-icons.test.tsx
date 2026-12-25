// Entity icons (owner item 3n) against a mocked API client: the picker model (recents, skin tone, search, grid moves),
// the renderer (Twemoji, uploads, the kind fallback), and the picker on a dashboard page (emoji, Lucide icon, remove,
// upload checks), the breadcrumb and the sidebar pin following the icon.
import { configure, fireEvent, render, waitFor, within } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import { twemojiFile } from "@/components/icons/emoji-file";
import { EntityIcon, iconOf } from "@/components/icons/entity-icon";
import {
  type EmojiData,
  gridRows,
  moveIn,
  readRecent,
  readTone,
  rememberIcon,
  searchEmoji,
  searchIcons,
  withTone,
  writeTone,
} from "@/components/icons/picker-model";
import { MAX_UPLOAD, readIcon } from "@/components/icons/upload-tab";
import type { OpName } from "@/lib/api";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

configure({ asyncUtilTimeout: 8000 });

describe("picker model", () => {
  const DATA: EmojiData = [
    [
      "smileys-emotion",
      [
        ["😀", "grinning face", "face grin happy smile"],
        ["😂", "face with tears of joy", "face joy laugh tear"],
      ],
    ],
    [
      "people-body",
      [["👍", "thumbs up", "+1 good hand like yes", ["👍🏻", "👍🏼", "👍🏽", "👍🏾", "👍🏿"]]],
    ],
    ["travel-places", [["🚀", "rocket", "launch space"]]],
  ];

  it("keeps recents per member, newest first, one entry per icon", () => {
    rememberIcon("mem_a", { type: "emoji", value: "🚀" });
    rememberIcon("mem_a", { type: "icon", value: "rocket", color: "brand" });
    rememberIcon("mem_a", { type: "emoji", value: "🚀" });
    expect(readRecent("mem_a").map((r) => r.value)).toEqual(["🚀", "rocket"]);
    // a re-colored icon replaces its entry
    rememberIcon("mem_a", { type: "icon", value: "rocket", color: "chart-3" });
    expect(readRecent("mem_a")[0]).toEqual({ type: "icon", value: "rocket", color: "chart-3" });
    expect(readRecent("mem_b")).toEqual([]);
    for (let i = 0; i < 30; i++) rememberIcon("mem_c", { type: "icon", value: `i-${i}` });
    expect(readRecent("mem_c")).toHaveLength(24);
  });

  it("applies the member's skin tone to emoji that have variants", () => {
    expect(readTone("mem_t")).toBe(0);
    writeTone("mem_t", 3);
    expect(readTone("mem_t")).toBe(3);
    const thumbs = DATA[1][1][0];
    expect(withTone(thumbs, 3)).toBe("👍🏽");
    expect(withTone(thumbs, 0)).toBe("👍");
    expect(withTone(DATA[0][1][0], 5)).toBe("😀");
  });

  it("searches labels and tags by every word, icons by name parts", () => {
    // labels starting with the query lead, then labels containing it
    expect(searchEmoji(DATA, "face").map((e) => e[0])).toEqual(["😂", "😀"]);
    expect(searchEmoji(DATA, "rocket").map((e) => e[0])).toEqual(["🚀"]);
    expect(searchEmoji(DATA, "joy LAUGH").map((e) => e[0])).toEqual(["😂"]);
    expect(searchEmoji(DATA, "space").map((e) => e[0])).toEqual(["🚀"]);
    expect(searchEmoji(DATA, "  ")).toEqual([]);
    const names = ["arrow-up", "arrow-down", "chart-line", "rocket"];
    expect(searchIcons(names, "arrow")).toEqual(["arrow-up", "arrow-down"]);
    expect(searchIcons(names, "line chart")).toEqual(["chart-line"]);
    expect(searchIcons(names, "")).toEqual(names);
  });

  it("lays sections out in rows and moves by arrows within and across them", () => {
    const rows = gridRows(
      [
        { id: "a", label: "A", cells: [1, 2, 3, 4, 5] },
        { id: "empty", label: "E", cells: [] },
        { id: "b", label: "B", cells: [6, 7] },
      ],
      3,
    );
    expect(rows.map((r) => (r.kind === "head" ? r.label : r.cells.join("")))).toEqual([
      "A",
      "123",
      "45",
      "B",
      "67",
    ]);
    expect(moveIn(rows, -1, "ArrowDown", 7)).toBe(0);
    expect(moveIn(rows, 1, "ArrowDown", 7)).toBe(4);
    // the shorter row below clamps the column
    expect(moveIn(rows, 4, "ArrowDown", 7)).toBe(6);
    expect(moveIn(rows, 2, "ArrowDown", 7)).toBe(4);
    expect(moveIn(rows, 5, "ArrowUp", 7)).toBe(3);
    expect(moveIn(rows, 1, "ArrowUp", 7)).toBe(-1);
    expect(moveIn(rows, 6, "ArrowDown", 7)).toBe(6);
    expect(moveIn(rows, 4, "ArrowRight", 7)).toBe(5);
    expect(moveIn(rows, 0, "ArrowLeft", 7)).toBe(0);
    expect(moveIn(rows, 3, "End", 7)).toBe(6);
    expect(moveIn(rows, 3, "Home", 7)).toBe(0);
    expect(moveIn(rows, 3, "x", 7)).toBe(-1);
  });
});

describe("EntityIcon", () => {
  it("draws Twemoji from the self-hosted set, uploads from /api/v1/icons, else the kind's icon", () => {
    expect(twemojiFile("🚀")).toBe("1f680");
    expect(twemojiFile("1️⃣")).toBe("31-20e3");
    expect(twemojiFile("🏳️‍🌈")).toBe("1f3f3-fe0f-200d-1f308");
    const r = render(
      <div>
        <EntityIcon icon={{ type: "emoji", value: "🚀" }} />
        <EntityIcon icon={{ type: "image", value: `${"a".repeat(64)}.png` }} />
        <EntityIcon icon={null} kind="flag" />
        <EntityIcon icon={null} />
      </div>,
    );
    const imgs = r.container.querySelectorAll("img");
    expect(imgs[0].getAttribute("src")).toBe("/emoji/1f680.svg");
    expect(imgs[1].getAttribute("src")).toBe(`/api/v1/icons/${"a".repeat(64)}.png`);
    expect(r.container.querySelectorAll("svg")).toHaveLength(1);
    // a broken emoji file falls back to the system font
    fireEvent.error(imgs[0]);
    expect(r.getByText("🚀")).toBeTruthy();
  });

  it("reads only well-formed icons from Op outputs", () => {
    expect(iconOf({ type: "icon", value: "rocket", color: "brand" })).toEqual({
      type: "icon",
      value: "rocket",
      color: "brand",
    });
    expect(iconOf({ type: "emoji", value: "🚀" })).toEqual({ type: "emoji", value: "🚀" });
    expect(iconOf({ type: "sticker", value: "x" })).toBeNull();
    expect(iconOf(null)).toBeNull();
    expect(iconOf("🚀")).toBeNull();
  });

  it("refuses uploads of other types or over 256 KB before sending them", async () => {
    const gif = new File(["GIF89a"], "a.gif", { type: "image/gif" });
    expect(await readIcon(gif)).toEqual({ error: "a.gif is not a PNG, SVG or WebP image" });
    const big = new File([new Uint8Array(MAX_UPLOAD + 1)], "big.png", { type: "image/png" });
    expect(await readIcon(big)).toEqual({ error: "big.png is larger than 256 KB" });
    const svg = new File(["<svg/>"], "i.svg", { type: "image/svg+xml" });
    expect(await readIcon(svg)).toEqual({ data: btoa("<svg/>") });
  });
});

describe("the icon picker on a dashboard", () => {
  const member = me({
    orgs: [
      org("acme", [
        project("app", [env("production", "production")], ["insights:read", "insights:write"]),
      ]),
    ],
  });
  const BASE = "/acme/app/production";
  const at = "2026-11-22T10:00:00Z";
  const dashboard = (icon: unknown) => ({
    id: "dsh_1",
    project_id: "prj_app",
    name: "Growth",
    description: null,
    tiles: [],
    variables: { range: "30d" },
    icon,
    created_by: "mem_1",
    created_at: at,
    updated_at: at,
  });

  /** `hold`: the update Op answers once it resolves */
  function setup(initial: unknown = null, hold?: Promise<void>) {
    let current = initial;
    const ops: Partial<Record<OpName, (input: Record<string, unknown>) => unknown>> = {
      "insights.list": () => ({ insights: [] }),
      "dashboards.get": () => dashboard(current),
      "dashboards.update": async (input) => {
        await hold;
        const icon = input.icon as { data?: string } | null;
        current = icon && "data" in icon ? { type: "image", value: `${"b".repeat(64)}.png` } : icon;
        return dashboard(current);
      },
    };
    const api = mockApi({ requests: signedIn(member), ops });
    return { api, r: renderRoute(`${BASE}/dashboards/dsh_1`, { api }) };
  }
  const updates = (api: ReturnType<typeof setup>["api"]) =>
    api.calls.filter((c) => c.name === "dashboards.update").map((c) => c.input);

  it("picks an emoji by filter and Enter; the breadcrumb and title show it", async () => {
    const { api, r } = setup();
    await r.user.click(await r.findByRole("button", { name: "Add icon" }));
    const filter = await r.findByRole("combobox", { name: "Emoji" }, { timeout: 60_000 });
    await waitFor(() => expect(document.activeElement).toBe(filter));
    expect(r.getByRole("tab", { name: "Emoji" }).getAttribute("aria-selected")).toBe("true");
    expect(r.getByRole("tab", { name: "Icons" })).toBeTruthy();
    expect(r.getByRole("tab", { name: "Upload" })).toBeTruthy();
    // the category bar jumps between groups
    expect(r.getByRole("button", { name: "Travel & places" })).toBeTruthy();
    await r.user.type(filter, "rocket");
    const grid = r.getByRole("listbox", { name: "Emoji" });
    await waitFor(() =>
      expect(within(grid).getAllByRole("option")[0].getAttribute("aria-label")).toBe("rocket"),
    );
    expect(filter.getAttribute("aria-activedescendant")).toBeTruthy();
    await r.user.keyboard("{Enter}");
    await waitFor(() =>
      expect(updates(api)).toEqual([
        { project_id: "prj_app", id: "dsh_1", icon: { type: "emoji", value: "🚀" } },
      ]),
    );
    const button = await r.findByRole("button", { name: "Change icon" });
    expect(button.querySelector("img")?.getAttribute("src")).toBe("/emoji/1f680.svg");
    const crumbs = r.getByRole("navigation", { name: "Breadcrumb" });
    await waitFor(() => expect(crumbs.querySelector('img[src="/emoji/1f680.svg"]')).toBeTruthy());
    // the member's recents lead the next open
    expect(readRecent("mem_1")[0]).toEqual({ type: "emoji", value: "🚀" });
  }, 90_000);

  it("picks a Lucide icon, removes it, and pins carry the icon", async () => {
    const { api, r } = setup({ type: "emoji", value: "📈" });
    // pinning the page stores its icon; the sidebar row draws it
    await r.findByRole("button", { name: "Change icon" });
    await r.user.click(r.getByRole("button", { name: "Pin to sidebar" }));
    const pins = () => JSON.parse(localStorage.getItem("ket:nav:pins:mem_1:prj_app") ?? "[]");
    await waitFor(() =>
      expect(pins()).toEqual([
        { path: "/dashboards/dsh_1", label: "Growth", icon: { type: "emoji", value: "📈" } },
      ]),
    );
    const pinRow = await r.findByRole("link", { name: "Growth" });
    expect(pinRow.querySelector('img[src="/emoji/1f4c8.svg"]')).toBeTruthy();

    await r.user.click(await r.findByRole("button", { name: "Change icon" }));
    await r.user.click(await r.findByRole("tab", { name: "Icons" }));
    // the whole Lucide set is transformed on first import: slow on a busy machine
    const filter = await r.findByRole("combobox", { name: "Icons" }, { timeout: 60_000 });
    await r.user.type(filter, "rocket");
    const grid = r.getByRole("listbox", { name: "Icons" });
    await waitFor(() =>
      expect(within(grid).getAllByRole("option")[0].getAttribute("aria-label")).toBe("rocket"),
    );
    await r.user.click(within(grid).getAllByRole("option")[0]);
    await waitFor(() =>
      expect(updates(api).at(-1)).toEqual({
        project_id: "prj_app",
        id: "dsh_1",
        icon: { type: "icon", value: "rocket" },
      }),
    );
    // the open page keeps its pin's icon current
    await waitFor(() => expect(pins()[0].icon).toEqual({ type: "icon", value: "rocket" }));

    await r.user.click(await r.findByRole("button", { name: "Change icon" }));
    await r.user.click(await r.findByRole("button", { name: "Remove" }));
    await waitFor(() =>
      expect(updates(api).at(-1)).toEqual({ project_id: "prj_app", id: "dsh_1", icon: null }),
    );
    expect(await r.findByRole("button", { name: "Add icon" })).toBeTruthy();
    // a removed icon leaves the pin too
    await waitFor(() => expect(pins()[0]).toEqual({ path: "/dashboards/dsh_1", label: "Growth" }));
  }, 90_000);

  it("uploads an image as base64, shows it at once, then the stored file", async () => {
    let answer = () => {};
    const { api, r } = setup(
      null,
      new Promise<void>((done) => {
        answer = done;
      }),
    );
    await r.user.click(await r.findByRole("button", { name: "Add icon" }));
    await r.user.click(await r.findByRole("tab", { name: "Upload" }));
    const input = (await r.findByTestId("icon-upload-input")) as HTMLInputElement;
    fireEvent.change(input, {
      target: { files: [new File(["<svg/>"], "logo.svg", { type: "image/svg+xml" })] },
    });
    await waitFor(() =>
      expect(updates(api)).toEqual([
        { project_id: "prj_app", id: "dsh_1", icon: { type: "image", data: btoa("<svg/>") } },
      ]),
    );
    // the file itself while the Op runs
    const button = await r.findByRole("button", { name: "Change icon" });
    expect(button.querySelector("img")?.getAttribute("src")).toBe(
      `data:image/svg+xml;base64,${btoa("<svg/>")}`,
    );
    answer();
    await waitFor(() =>
      expect(button.querySelector("img")?.getAttribute("src")).toBe(
        `/api/v1/icons/${"b".repeat(64)}.png`,
      ),
    );
  });
});
