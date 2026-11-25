// #173 git repo browser against the mocked API client: file list with last commits, README, ref switcher with the
// deployed marker, file view with line links, blame, commit list and diffs, empty repo. Monaco's colorizer is
// replaced (it needs a real browser); Markdown rendering (marked + DOMPurify) runs for real.
import { waitFor, within } from "@testing-library/react";
import { describe, expect, it, vi } from "vitest";
import { parseGitSearch, refItems } from "@/components/git/browser";
import { lineHash, parseLineHash } from "@/components/git/code-view";
import { highlightable } from "@/components/git/highlight";
import { ApiError, type OpInput } from "@/lib/api";
import { formatAgo } from "@/lib/i18n";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

vi.mock("@/components/git/highlight", async (orig) => ({
  ...(await orig<typeof import("@/components/git/highlight")>()),
  highlightLines: async () => null,
}));

const ME = me({
  orgs: [org("acme", [project("app", [env("production", "production")], ["scripts:read"])])],
});

const C1 = "c".repeat(40);
const C2 = "d".repeat(40);
const ident = (time: string) => ({ name: "Ada", email: "ada@example.com", time });
const commit = (sha: string, message: string, parents: string[] = []) => ({
  sha,
  tree: "f".repeat(40),
  parents,
  author: ident("2026-11-20T10:00:00Z"),
  committer: ident("2026-11-20T10:00:00Z"),
  message,
});
const COMMITS = {
  [C1]: commit(C1, "first\n"),
  [C2]: commit(C2, "add readme\n\nwith a body", [C1]),
};

const notFound = () => new ApiError(404, "not_found", "unknown revision");

type Ops = NonNullable<NonNullable<Parameters<typeof mockApi>[0]>["ops"]>;

function api(ops: Ops = {}) {
  return mockApi({
    requests: signedIn(ME),
    ops: {
      "git_repos.get": () => ({
        default_branch: "main",
        envs: [
          {
            slug: "production",
            branch: "env/production",
            head: C2,
            deployed: C1,
            ahead: 1,
          },
        ],
      }),
      "git_refs.list": () => ({
        refs: [
          { name: "refs/heads/env/production", sha: C2 },
          { name: "refs/heads/main", sha: C2 },
          { name: "refs/heads/feature/x", sha: C1 },
          { name: "refs/tags/v1", sha: C1 },
          { name: "refs/ket/deployed/production", sha: C2 },
        ],
        next: null,
      }),
      "git_trees.get": (i: OpInput) =>
        i.path === "scripts"
          ? {
              commit: C2,
              path: "scripts",
              entries: [{ name: "a.ts", path: "scripts/a.ts", type: "blob", mode: "100644" }],
            }
          : {
              commit: C2,
              path: "",
              entries: [
                { name: "README.md", path: "README.md", type: "blob", mode: "100644" },
                { name: "scripts", path: "scripts", type: "tree", mode: "40000" },
              ],
            },
      "git_trees.last_commits": (i: OpInput) => ({
        commit: C2,
        path: i.path ?? "",
        latest: C2,
        entries: [
          { name: "README.md", commit: C2 },
          { name: "scripts", commit: C1 },
          { name: "a.ts", commit: C1 },
        ],
        commits: [COMMITS[C2], COMMITS[C1]],
        truncated: false,
      }),
      "git_blobs.get": (i: OpInput) =>
        i.path === "README.md"
          ? {
              encoding: "utf-8",
              size: 40,
              content: "# Hello repo\n\nSome **bold** text.\n<script>alert(1)</script>\n",
            }
          : { encoding: "utf-8", size: 24, content: "const a = 1;\nconst b = 2;\nexport {};\n" },
      "git.blame": () => ({
        commit: C2,
        path: "scripts/a.ts",
        lines: 3,
        ranges: [
          { start: 1, count: 2, commit: C1 },
          { start: 3, count: 1, commit: C2 },
        ],
        commits: [COMMITS[C2], COMMITS[C1]],
        truncated: false,
      }),
      "git.log": () => ({ commits: [COMMITS[C2], COMMITS[C1]], next: null }),
      "git_commits.get": (i: OpInput) => ({
        commit: COMMITS[i.sha as string] ?? COMMITS[C2],
        base: C1,
        additions: 2,
        deletions: 1,
        truncated: false,
        files: [
          {
            path: "scripts/a.ts",
            status: "modified",
            binary: false,
            too_large: false,
            additions: 2,
            deletions: 1,
            hunks: [
              {
                old_start: 1,
                old_lines: 2,
                new_start: 1,
                new_lines: 3,
                lines: [" const a = 1;", "-const b = 1;", "+const b = 2;", "+export {};"],
              },
            ],
          },
          { path: "logo.png", status: "added", binary: true, additions: 0, deletions: 0 },
        ],
      }),
      ...ops,
    },
  });
}

describe("helpers", () => {
  it("parses line hashes, search params and refs", () => {
    expect(parseLineHash("#L12")).toEqual([12, 12]);
    expect(parseLineHash("L20-L12")).toEqual([12, 20]);
    expect(parseLineHash("#nope")).toBeNull();
    expect(lineHash([3, 3])).toBe("L3");
    expect(lineHash([3, 9])).toBe("L3-L9");
    expect(parseGitSearch({ ref: 1, path: "/a/b/", view: "bogus", sha: "" })).toEqual({
      ref: "1",
      path: "a/b",
    });
    const items = refItems(
      [
        { name: "refs/heads/env/production", sha: C1 },
        { name: "refs/ket/deployed/production", sha: C1 },
        { name: "refs/tags/v1", sha: C2 },
      ],
      C2,
    );
    expect(items.map((i) => [i.value, i.group, !!i.deployed])).toEqual([
      [C2, "commit", false],
      ["env/production", "envs", true],
      ["refs/ket/deployed/production", "deployed_refs", false],
      ["v1", "tags", false],
    ]);
    expect(formatAgo("2026-11-20T10:00:00Z", Date.parse("2026-11-22T10:00:00Z"))).toBe(
      "2 days ago",
    );
  });
});

describe("/git repo browser", () => {
  it("lists the root with the last commit per entry, renders the README and marks deployed refs", async () => {
    const { findByRole, getByRole, findByTestId, user } = renderRoute("/acme/app/production/git", {
      api: api(),
    });
    const files = await findByRole("table", { name: "Files" });
    expect(await within(files).findByRole("link", { name: "README.md" })).toBeTruthy();
    expect(within(files).getByRole("link", { name: "scripts" })).toBeTruthy();
    expect(await within(files).findByRole("link", { name: "first" })).toBeTruthy();
    expect(within(files).getByRole("link", { name: "add readme" })).toBeTruthy();

    const md = await findByTestId("markdown");
    // happy-dom's parser drops a leading block element inside DOMPurify; a browser keeps the <h1>
    expect(md.textContent).toContain("Hello repo");
    expect(md.querySelector("strong")?.textContent).toBe("bold");
    expect(md.querySelector("script")).toBeNull();
    expect(md.textContent).toContain("<script>alert(1)</script>");

    await user.click(getByRole("combobox", { name: "Branch or tag" }));
    const env = await findByRole("option", { name: /env\/production/ });
    expect(within(env).getByText("deployed")).toBeTruthy();
    expect(getByRole("option", { name: "deployed in production" })).toBeTruthy();
    expect(getByRole("option", { name: "v1" })).toBeTruthy();
  });

  it("opens a directory and a file with line links, raw/download and blame", async () => {
    const a = api();
    const { findByRole, getByRole, user, router } = renderRoute("/acme/app/production/git", {
      api: a,
    });
    await user.click(await findByRole("link", { name: "scripts" }));
    expect(await findByRole("link", { name: "a.ts" })).toBeTruthy();
    expect(getByRole("navigation", { name: "Path" }).textContent).toContain("scripts");
    await user.click(getByRole("link", { name: "a.ts" }));

    const code = await findByRole("table", { name: "Contents of scripts/a.ts" });
    expect(within(code).getByText("const b = 2;")).toBeTruthy();
    expect(getByRole("link", { name: "Raw" })).toBeTruthy();
    expect(getByRole("link", { name: "Download" }).getAttribute("download")).toBe("a.ts");

    await user.click(within(code).getByRole("link", { name: "Line 2" }));
    await waitFor(() => expect(router.state.location.hash).toBe("L2"));
    await waitFor(() => expect(code.querySelector("#L2")?.className).toContain("bg-warning"));

    await user.click(getByRole("link", { name: "Blame" }));
    const blame = await findByRole("table", { name: "Blame of scripts/a.ts" });
    expect(within(blame).getByRole("link", { name: "first" })).toBeTruthy();
    expect(within(blame).getByRole("link", { name: "add readme" })).toBeTruthy();
    expect(a.calls.some((c) => c.name === "git.blame")).toBe(true);
  });

  it("lists commits and shows a commit diff", async () => {
    const { findByRole, getByRole, getByText, user } = renderRoute(
      "/acme/app/production/git?view=commits",
      { api: api() },
    );
    const list = await findByRole("region", { name: "Commit history" });
    expect(within(list).getByText("Commits on Nov 20, 2026")).toBeTruthy();
    await user.click(within(list).getByRole("link", { name: "add readme" }));

    expect(await findByRole("heading", { name: "add readme" })).toBeTruthy();
    expect(getByText("with a body")).toBeTruthy();
    const diff = getByRole("table", { name: "Changes in scripts/a.ts" });
    expect(within(diff).getByText("const b = 2;")).toBeTruthy();
    expect(within(diff).getByText("@@ -1,2 +1,3 @@")).toBeTruthy();
    expect(getByText("Binary file changed.")).toBeTruthy();

    await user.click(getByRole("button", { name: "Collapse scripts/a.ts" }));
    expect(() => getByRole("table", { name: "Changes in scripts/a.ts" })).toThrow();
  });

  it("links an env branch to its undeployed changes", async () => {
    const { findByRole } = renderRoute("/acme/app/production/git?ref=env%2Fproduction", {
      api: api(),
    });
    const link = await findByRole("link", { name: "1 commit not deployed: compare" });
    expect(link.getAttribute("href")).toContain(`base=${C1}`);
  });

  it("shows the empty state for a repository without commits", async () => {
    const { findByText } = renderRoute("/acme/app/production/git", {
      api: api({
        "git_trees.get": () => {
          throw notFound();
        },
      }),
    });
    expect(await findByText("This repository is empty")).toBeTruthy();
  });
});

describe("review fixes (#173)", () => {
  it("colorizes only bounded text, split on \n like the line table", () => {
    expect(highlightable("a\rb\r\nc\n")).toBe("ab\nc\n");
    expect(highlightable("x\n".repeat(2001))).toBeNull();
    expect(highlightable("x".repeat(256 * 1024 + 1))).toBeNull();
  });

  it("serves an SVG's Raw and Download as plain text and only the <img> as SVG", async () => {
    const had = URL.createObjectURL;
    URL.createObjectURL = (b: Blob | MediaSource) => `blob:${(b as Blob).type}`;
    const hadRevoke = URL.revokeObjectURL;
    URL.revokeObjectURL = () => {};
    try {
      const { findByRole, getByRole } = renderRoute(
        "/acme/app/production/git?path=logo.svg&view=blob",
        {
          api: api({
            "git_blobs.get": () => ({
              encoding: "utf-8",
              size: 30,
              content: '<svg onload="alert(1)"></svg>\n',
            }),
          }),
        },
      );
      const img = await findByRole("img", { name: "logo.svg" });
      expect(img.getAttribute("src")).toBe("blob:image/svg+xml");
      expect(getByRole("link", { name: "Raw" }).getAttribute("href")).toBe(
        "blob:text/plain;charset=utf-8",
      );
      expect(getByRole("link", { name: "Download" }).getAttribute("href")).toBe(
        "blob:text/plain;charset=utf-8",
      );
    } finally {
      URL.createObjectURL = had;
      URL.revokeObjectURL = hadRevoke;
    }
  });

  // happy-dom makes DOMPurify a no-op, so this proves the marked-level guard; browsers get both
  it("strips javascript: links and event handlers from Markdown", async () => {
    const { findByTestId } = renderRoute("/acme/app/production/git", {
      api: api({
        "git_blobs.get": () => ({
          encoding: "utf-8",
          size: 60,
          content:
            "intro\n\n[x](javascript:alert(1)) [y](jav&#x61;script:alert(1)) [z](<JAVA\tSCRIPT:x>) [ok](https://a.b)\n\n<img src=x onerror=alert(1)>\n",
        }),
      }),
    });
    const md = await findByTestId("markdown");
    await waitFor(() => expect(md.textContent).toContain("intro"));
    const hrefs = [...md.querySelectorAll("a")].map((a) => a.getAttribute("href") ?? "");
    expect(hrefs).toContain("https://a.b");
    for (const h of hrefs) expect(h.replace(/\s/g, "")).not.toMatch(/^javascript:/i);
    for (const el of md.querySelectorAll("*")) expect(el.getAttribute("onerror")).toBeNull();
  });

  it("confirms a copy, and says so when the clipboard is missing", async () => {
    const { findByRole, findByText, getByRole, user } = renderRoute(
      "/acme/app/production/git?path=scripts%2Fa.ts&view=blob",
      { api: api() },
    );
    await findByRole("table", { name: "Contents of scripts/a.ts" });
    await user.click(getByRole("button", { name: "Copy path" }));
    expect(await findByText("Copied")).toBeTruthy();

    const had = Object.getOwnPropertyDescriptor(navigator, "clipboard");
    Object.defineProperty(navigator, "clipboard", { value: undefined, configurable: true });
    try {
      await user.click(getByRole("button", { name: "Copy path" }));
      expect(await findByText("Could not copy; the clipboard is not available here.")).toBeTruthy();
    } finally {
      if (had) Object.defineProperty(navigator, "clipboard", had);
      else delete (navigator as { clipboard?: unknown }).clipboard;
    }
  });

  it("starts big diffs collapsed with a Load diff button, and flags a failed ref list", async () => {
    const lines = Array.from({ length: 600 }, (_, i) => `+l${i}`);
    const { findByRole, getByRole, queryByRole, user } = renderRoute(
      `/acme/app/production/git?view=commit&sha=${C2}`,
      {
        api: api({
          "git_refs.list": () => {
            throw new ApiError(500, "internal", "boom");
          },
          "git_commits.get": () => ({
            commit: COMMITS[C2],
            base: C1,
            additions: 600,
            deletions: 0,
            truncated: false,
            files: [
              {
                path: "big.txt",
                status: "added",
                binary: false,
                too_large: false,
                additions: 600,
                deletions: 0,
                hunks: [{ old_start: 0, old_lines: 0, new_start: 1, new_lines: 600, lines }],
              },
            ],
          }),
        }),
      },
    );
    const load = await findByRole("button", { name: "Load diff (600 changed lines)" });
    expect(queryByRole("table", { name: "Changes in big.txt" })).toBeNull();
    expect(getByRole("alert").textContent).toBe("Could not load branches and tags.");
    await user.click(load);
    expect(getByRole("table", { name: "Changes in big.txt" })).toBeTruthy();
  });
});
