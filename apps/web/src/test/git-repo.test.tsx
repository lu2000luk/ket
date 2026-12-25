// The repo page as a GitHub-style repository (Milestone F) against the mocked API client: home with counts and the
// latest commit, navigation, editing in place (commit to the branch, conflicts with rebase / overwrite / new
// branch, env branches with a promotion), new files, uploads, deletes, branches with undo, tags, compare with a
// deploy request, split diffs. Monaco is a textarea here (the real editor needs a browser).
import { waitFor, within } from "@testing-library/react";
import type { ChangeEvent } from "react";
import { describe, expect, it, vi } from "vitest";
import { patchBranch, pathError, toBase64 } from "@/components/git/edit";
import { splitRows } from "@/components/git/history";
import { globMatch, resolveRepoPath } from "@/components/git/shared";
import type { CodeEditorProps, DiffEditorProps } from "@/components/scripts/editor-loader";
import { ApiError, type OpInput } from "@/lib/api";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

vi.mock("@/components/git/highlight", async (orig) => ({
  ...(await orig<typeof import("@/components/git/highlight")>()),
  highlightLines: async () => null,
}));

vi.mock("@/components/scripts/code-editor", () => ({
  default: (p: CodeEditorProps) => (
    <textarea
      aria-label={p.label}
      value={p.value}
      onChange={(e: ChangeEvent<HTMLTextAreaElement>) => p.onChange?.(e.target.value)}
    />
  ),
  DiffEditor: (p: DiffEditorProps) => (
    <section aria-label={p.label}>
      <pre data-side="original">{p.original}</pre>
      <pre data-side="modified">{p.modified}</pre>
    </section>
  ),
}));

const PERMS = ["scripts:read", "scripts:write", "scripts:deploy"];
const ME = me({
  orgs: [
    org("acme", [
      project("app", [env("production", "production"), env("staging", "staging")], PERMS),
    ]),
  ],
});

const C1 = "c".repeat(40);
const C2 = "d".repeat(40);
const C3 = "e".repeat(40);
const ident = { name: "Ada Lovelace", email: "ada@example.com", time: "2026-11-20T10:00:00Z" };
const commit = (sha: string, message: string, parents: string[] = []) => ({
  sha,
  tree: "f".repeat(40),
  parents,
  author: ident,
  committer: ident,
  message,
});
const COMMITS = { [C1]: commit(C1, "first\n"), [C2]: commit(C2, "add readme\n", [C1]) };

type Ops = NonNullable<NonNullable<Parameters<typeof mockApi>[0]>["ops"]>;

function api(ops: Ops = {}, protectedEnv = false) {
  return mockApi({
    requests: signedIn(ME),
    ops: {
      "git_repos.get": () => ({
        default_branch: "main",
        protected: ["release/*"],
        clone_path: "/acme/app.git",
        envs: [
          {
            env_id: "env_production",
            slug: "production",
            branch: "env/production",
            head: C2,
            deployed: C2,
            ahead: 0,
            protected: protectedEnv,
          },
        ],
      }),
      "git_refs.list": () => ({
        refs: [
          { name: "refs/heads/env/production", sha: C2, updated_at: ident.time, updated_by: "Ada" },
          { name: "refs/heads/main", sha: C2, updated_at: ident.time, updated_by: "Ada" },
          { name: "refs/heads/feature/x", sha: C1, updated_at: ident.time, updated_by: "Ada" },
          { name: "refs/heads/release/1", sha: C1, updated_at: ident.time, updated_by: "Ada" },
          { name: "refs/tags/v1", sha: C1, updated_at: ident.time, updated_by: "Ada" },
          { name: "refs/ket/deployed/production", sha: C2 },
        ],
        next: null,
      }),
      "git_trees.get": (i: OpInput) => ({
        commit: C2,
        path: i.path ?? "",
        entries:
          i.path === "scripts"
            ? [{ name: "a.ts", path: "scripts/a.ts", type: "blob", mode: "100644" }]
            : [
                { name: "README.md", path: "README.md", type: "blob", mode: "100644" },
                { name: "scripts", path: "scripts", type: "tree", mode: "40000" },
              ],
      }),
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
      "git.log": (i: OpInput) => ({
        commits: i.limit === 1 ? [COMMITS[C2]] : [COMMITS[C2], COMMITS[C1]],
        next: null,
        ...(i.count ? { total: 2, total_capped: false } : {}),
      }),
      "git_blobs.get": (i: OpInput) => {
        if (i.path === "README.md")
          return {
            encoding: "utf-8",
            size: 60,
            content: "# Hello\n\nSee [the script](scripts/a.ts) and ![logo](img/logo.png).\n",
          };
        if (i.path === "scripts/a.ts")
          return { encoding: "utf-8", size: 13, content: "const a = 1;\n" };
        throw new ApiError(404, "not_found", "no such path");
      },
      "git_commits.get": () => ({
        commit: COMMITS[C2],
        base: C1,
        additions: 1,
        deletions: 1,
        truncated: false,
        files: [
          {
            path: "scripts/a.ts",
            status: "modified",
            binary: false,
            too_large: false,
            additions: 1,
            deletions: 1,
            hunks: [
              {
                old_start: 1,
                old_lines: 1,
                new_start: 1,
                new_lines: 1,
                lines: ["-const a = 0;", "+const a = 1;"],
              },
            ],
          },
        ],
      }),
      "git_commits.create": (i: OpInput) => ({
        branch: `refs/heads/${i.branch}`,
        commit: commit(C3, String(i.message), [C2]),
        messages: [],
        deploy_request_id: null,
      }),
      ...ops,
    },
  });
}

const calls = (a: ReturnType<typeof api>, name: string) =>
  a.calls.filter((c) => c.name === name).map((c) => c.input as Record<string, unknown>);

describe("helpers", () => {
  it("resolves README paths, globs, split rows, paths, branch names and base64", () => {
    expect(resolveRepoPath("docs", "../scripts/a.ts#L2")).toBe("scripts/a.ts");
    expect(resolveRepoPath("docs", "/README.md")).toBe("README.md");
    expect(resolveRepoPath("", "../x")).toBeNull();
    expect(resolveRepoPath("", "https://a.b")).toBeNull();
    expect(resolveRepoPath("", "#top")).toBeNull();
    expect(globMatch(["release/*"], "release/1.2")).toBe(true);
    expect(globMatch(["main"], "main2")).toBe(false);
    expect(
      splitRows({ old_start: 1, new_start: 1, lines: [" a", "-b", "-c", "+B", " d"] }).map(
        ([l, r]) => [l?.n ?? null, l?.text ?? null, r?.n ?? null, r?.text ?? null],
      ),
    ).toEqual([
      [1, "a", 1, "a"],
      [2, "b", 2, "B"],
      [3, "c", null, null],
      [4, "d", 3, "d"],
    ]);
    expect(pathError("a/b.ts")).toBeNull();
    expect(pathError("a/../b")).not.toBeNull();
    expect(pathError("dir/")).not.toBeNull();
    expect(pathError(".git/config")).not.toBeNull();
    expect(patchBranch("Ada Lovelace", ["ada-lovelace-patch-1"])).toBe("ada-lovelace-patch-2");
    expect(toBase64(new Uint8Array([0, 255, 104, 105]))).toBe("AP9oaQ==");
  });
});

describe("repo home", () => {
  it("shows tabs with counts, the latest commit with the commit count, the clone URL and a linked README", async () => {
    const a = api();
    const { findByRole, findByText, findByTestId, getByRole, user, router } = renderRoute(
      "/acme/app/production/git",
      { api: a },
    );
    const tabs = await findByRole("navigation", { name: "Repository sections" });
    await waitFor(() =>
      expect(within(tabs).getByRole("link", { name: /Branches\s*4/ })).toBeTruthy(),
    );
    expect(within(tabs).getByRole("link", { name: /Tags\s*1/ })).toBeTruthy();
    expect(within(tabs).getByRole("link", { name: /Code/ }).getAttribute("aria-current")).toBe(
      "page",
    );
    const bar = await findByTestId("latest-commit");
    expect(await within(bar).findByText("2 commits")).toBeTruthy();
    expect(within(bar).getByText("Ada Lovelace")).toBeTruthy();
    expect(within(bar).getByText(C2.slice(0, 7))).toBeTruthy();
    expect(getByRole("link", { name: "4 branches" })).toBeTruthy();

    await user.click(getByRole("button", { name: /Clone/ }));
    expect(
      ((await findByRole("textbox", { name: "Clone URL" })) as HTMLInputElement).value,
    ).toMatch(/\/acme\/app\.git$/);
    await findByText(/Sign in with your email/);

    // README: relative link to a repo file, relative image loaded through git_blobs.get
    const md = await findByTestId("markdown");
    await waitFor(() => expect(md.querySelector("a")).toBeTruthy());
    expect(md.querySelector("a")?.getAttribute("href")).toContain("path=scripts%2Fa.ts");
    expect(md.querySelector("img")?.getAttribute("data-repo-path")).toBe("img/logo.png");
    await waitFor(() =>
      expect(calls(a, "git_blobs.get").some((c) => c.path === "img/logo.png")).toBe(true),
    );
    await user.click(md.querySelector("a") as HTMLAnchorElement);
    await waitFor(() =>
      expect(router.state.location.search).toMatchObject({ path: "scripts/a.ts" }),
    );
  });

  it("navigates into a directory with a .. row and back", async () => {
    const { findByRole, getByRole, user, router } = renderRoute("/acme/app/production/git", {
      api: api(),
    });
    await user.click(await findByRole("link", { name: "scripts" }));
    await user.click(await findByRole("link", { name: "Parent directory" }));
    // the views open on the current environment's branch, not the clone HEAD (main)
    await waitFor(() => expect(router.state.location.search).toEqual({ ref: "env/production" }));
    expect(getByRole("table", { name: "Files" })).toBeTruthy();
  });

  it("shows a commit as a split diff", async () => {
    const { findByRole } = renderRoute(
      `/acme/app/production/git?view=commit&sha=${C2}&diff=split`,
      {
        api: api(),
      },
    );
    const diff = await findByRole("table", { name: "Changes in scripts/a.ts" });
    const row = within(diff).getAllByRole("row")[1];
    expect(row.textContent).toContain("const a = 0;");
    expect(row.textContent).toContain("const a = 1;");
  });
});

describe("editing in place", () => {
  it("edits a file and commits it to the branch with the opened head as parent", async () => {
    const a = api();
    const { findByRole, user, router } = renderRoute(
      "/acme/app/production/git?ref=main&path=scripts%2Fa.ts&view=edit",
      { api: a },
    );
    const editor = (await findByRole("textbox", {
      name: "Editing scripts/a.ts",
    })) as HTMLTextAreaElement;
    expect(editor.value).toBe("const a = 1;\n");
    await user.clear(editor);
    await user.type(editor, "const a = 2;");
    await user.click(await findByRole("button", { name: "Commit changes" }));
    const dialog = await findByRole("dialog");
    await user.type(within(dialog).getByRole("textbox", { name: "Commit message" }), "Bump a");
    await user.type(within(dialog).getByRole("textbox", { name: /Extended description/ }), "why");
    await user.click(within(dialog).getByRole("button", { name: "Commit changes" }));
    await waitFor(() => expect(calls(a, "git_commits.create")).toHaveLength(1));
    expect(calls(a, "git_commits.create")[0]).toMatchObject({
      branch: "main",
      parent: C2,
      message: "Bump a\n\nwhy",
      files: [{ path: "scripts/a.ts", content: "const a = 2;" }],
    });
    await waitFor(() =>
      expect(router.state.location.search).toMatchObject({ view: "blob", ref: "main" }),
    );
  });

  it("a commit the forge took as a pull request says so and keeps the editor open", async () => {
    const a = api({
      "git_commits.create": () => ({
        branch: "main",
        commit: { sha: C3 },
        messages: [],
        forge: { pull_request: { number: 7, url: "https://x.test/pull/7", target_branch: "main" } },
      }),
    });
    const { findByRole, findByText, queryByText, user, router } = renderRoute(
      "/acme/app/production/git?ref=main&path=scripts%2Fa.ts&view=edit",
      { api: a },
    );
    await user.type(await findByRole("textbox", { name: "Editing scripts/a.ts" }), "// x");
    await user.click(await findByRole("button", { name: "Commit changes" }));
    const dialog = await findByRole("dialog");
    await user.click(within(dialog).getByRole("button", { name: "Commit changes" }));
    expect(await findByText(/main is unchanged: pull request #7/)).toBeTruthy();
    expect(queryByText(/^Committed/)).toBeNull();
    expect(router.state.location.search).toMatchObject({ view: "edit" });
  });

  it("renames by editing the path, refusing a path that exists", async () => {
    const a = api({
      "git_blobs.get": (i: OpInput) => {
        if (i.path === "scripts/a.ts") return { encoding: "utf-8", size: 2, content: "x\n" };
        if (i.path === "taken.ts") return { encoding: "utf-8", size: 1, content: "y" };
        throw new ApiError(404, "not_found", "no such path");
      },
    });
    const { findByRole, findByText, user } = renderRoute(
      "/acme/app/production/git?ref=main&path=scripts%2Fa.ts&view=edit",
      { api: a },
    );
    const path = await findByRole("textbox", { name: "File path" });
    await user.clear(path);
    await user.type(path, "taken.ts");
    await user.click(await findByRole("button", { name: "Commit changes" }));
    expect(await findByText("A file already exists at this path.")).toBeTruthy();
    await user.clear(path);
    await user.type(path, "lib/b.ts");
    await user.click(await findByRole("button", { name: "Commit changes" }));
    const dialog = await findByRole("dialog");
    await user.click(within(dialog).getByRole("button", { name: "Commit changes" }));
    await waitFor(() =>
      expect(calls(a, "git_commits.create")[0]).toMatchObject({
        message: "Rename scripts/a.ts to lib/b.ts",
        files: [{ path: "lib/b.ts", from_path: "scripts/a.ts", content: "x\n" }],
      }),
    );
  });

  it("a moved branch: commit on top (rebase), or put this version on top of the new head", async () => {
    let n = 0;
    const a = api({
      "git_commits.create": (i: OpInput) => {
        n++;
        if (n === 1)
          throw new ApiError(409, "conflict", "the branch moved", { head: C1, conflicts: [] });
        if (n === 2 && !i.rebase) throw new Error("expected a rebase");
        if (n === 3)
          throw new ApiError(409, "conflict", "the branch moved and changed these files", {
            head: C3,
            conflicts: ["scripts/a.ts"],
          });
        return { branch: `refs/heads/${i.branch}`, commit: commit(C3, "x"), messages: [] };
      },
    });
    const { findByRole, findByText, user } = renderRoute(
      "/acme/app/production/git?ref=main&path=scripts%2Fa.ts&view=edit",
      { api: a },
    );
    await user.type(await findByRole("textbox", { name: "Editing scripts/a.ts" }), "// more");
    await user.click(await findByRole("button", { name: "Commit changes" }));
    let dialog = await findByRole("dialog");
    await user.click(within(dialog).getByRole("button", { name: "Commit changes" }));
    expect(await findByText(/main moved to cccccc/)).toBeTruthy();
    await user.click(within(dialog).getByRole("button", { name: "Commit on top" }));
    await waitFor(() =>
      expect(calls(a, "git_commits.create")[1]).toMatchObject({ rebase: true, parent: C2 }),
    );

    // a second edit whose file changed upstream
    await user.click(await findByRole("link", { name: "Edit scripts/a.ts" }));
    await user.type(await findByRole("textbox", { name: "Editing scripts/a.ts" }), "// again");
    await user.click(await findByRole("button", { name: "Commit changes" }));
    dialog = await findByRole("dialog");
    await user.click(within(dialog).getByRole("button", { name: "Commit changes" }));
    expect(await within(dialog).findByText("scripts/a.ts")).toBeTruthy();
    await user.click(within(dialog).getByRole("button", { name: "Put my version on top" }));
    await waitFor(() => expect(calls(a, "git_commits.create")[3]).toMatchObject({ parent: C3 }));
  });

  it("an edit on production goes to a new branch and opens a deploy request", async () => {
    const a = api(
      {
        "git_branches.promote": () => ({
          name: "refs/heads/env/production",
          status: "ok",
          reason: null,
          messages: ["production requires approval for deploys"],
          deploy_request_id: "dpr_1",
        }),
      },
      true,
    );
    const { findByRole, getByText, user, router } = renderRoute(
      "/acme/app/production/git?ref=env%2Fproduction&path=scripts%2Fa.ts&view=edit",
      { api: a },
    );
    await user.type(await findByRole("textbox", { name: "Editing scripts/a.ts" }), "// prod");
    await user.click(await findByRole("button", { name: "Commit changes" }));
    const dialog = await findByRole("dialog");
    // production defaults to a new branch; direct would say it deploys and need a confirmation
    expect(
      within(dialog).getByRole("checkbox", { name: /Open a deploy request for production/ }),
    ).toBeTruthy();
    await user.click(within(dialog).getByRole("radio", { name: /Commit directly/ }));
    expect(getByText("This commit deploys to production")).toBeTruthy();
    const submit = within(dialog).getByRole("button", { name: "Commit changes" });
    expect((submit as HTMLButtonElement).disabled).toBe(true);
    await user.click(within(dialog).getByRole("radio", { name: /new branch/ }));
    await user.click(within(dialog).getByRole("button", { name: "Commit to new branch" }));
    await waitFor(() => expect(calls(a, "git_branches.promote")).toHaveLength(1));
    expect(calls(a, "git_commits.create")[0]).toMatchObject({
      branch: "ada-lovelace-patch-1",
      create: true,
      from: C2,
    });
    expect(calls(a, "git_branches.promote")[0]).toMatchObject({
      env_id: "env_production",
      from: "ada-lovelace-patch-1",
    });
    await waitFor(() =>
      expect(router.state.location.pathname).toBe("/acme/app/production/deploy-requests/dpr_1"),
    );
  });

  it("creates a new file in a directory and deletes a file", async () => {
    const a = api();
    const { findByRole, user, router } = renderRoute(
      "/acme/app/production/git?ref=main&path=scripts&view=new",
      { api: a },
    );
    const path = (await findByRole("textbox", { name: "File path" })) as HTMLInputElement;
    expect(path.value).toBe("scripts/");
    await user.type(path, "b.ts");
    await user.type(
      await findByRole("textbox", { name: "Editing scripts/b.ts" }),
      "export const b = 1;",
    );
    await user.click(await findByRole("button", { name: "Commit changes" }));
    let dialog = await findByRole("dialog");
    await user.click(within(dialog).getByRole("button", { name: "Commit changes" }));
    await waitFor(() =>
      expect(calls(a, "git_commits.create")[0]).toMatchObject({
        message: "Create b.ts",
        files: [{ path: "scripts/b.ts", content: "export const b = 1;" }],
      }),
    );

    await router.navigate({
      to: "/acme/app/production/git" as "/",
      search: { ref: "main", path: "scripts/a.ts", view: "blob" } as never,
    });
    await user.click(await findByRole("button", { name: "More actions" }));
    await user.click(await findByRole("menuitem", { name: "Delete file" }));
    dialog = await findByRole("dialog");
    await user.click(within(dialog).getByRole("button", { name: "Commit changes" }));
    await waitFor(() =>
      expect(calls(a, "git_commits.create")[1]).toMatchObject({
        message: "Delete scripts/a.ts",
        files: [{ path: "scripts/a.ts", delete: true }],
      }),
    );
  });

  it("uploads files as base64", async () => {
    const a = api();
    const { findByRole, findByTestId, user } = renderRoute(
      "/acme/app/production/git?ref=main&path=assets&view=upload",
      { api: a },
    );
    const input = (await findByTestId("upload-input")) as HTMLInputElement;
    await user.upload(input, new File([new Uint8Array([104, 105])], "hi.txt"));
    expect(await findByRole("list", { name: "Files to upload" })).toBeTruthy();
    await user.click(await findByRole("button", { name: "Commit changes" }));
    const dialog = await findByRole("dialog");
    await user.click(within(dialog).getByRole("button", { name: "Commit changes" }));
    await waitFor(() =>
      expect(calls(a, "git_commits.create")[0]).toMatchObject({
        message: "Add files via upload",
        files: [{ path: "assets/hi.txt", content: "aGk=", encoding: "base64" }],
      }),
    );
  });
});

describe("branches, tags and compare", () => {
  it("groups branches, protects the default and protected ones, deletes with undo", async () => {
    const a = api({
      "git_branches.delete": () => ({ name: "refs/heads/feature/x", sha: C1 }),
      "git_branches.create": () => ({ name: "refs/heads/feature/x", sha: C1 }),
    });
    const { findByRole, getByRole, queryByRole, findByText, user } = renderRoute(
      "/acme/app/production/git?view=branches",
      { api: a },
    );
    const envs = await findByRole("region", { name: "Environments" });
    expect(within(envs).getByText("deployed")).toBeTruthy();
    expect(getByRole("region", { name: "Default branch" }).textContent).toContain("main");
    await user.click(getByRole("button", { name: "Actions for release/1" }));
    expect(await findByRole("menuitem", { name: "Copy name" })).toBeTruthy();
    expect(queryByRole("menuitem", { name: "Delete branch" })).toBeNull();
    await user.keyboard("{Escape}");
    await user.click(getByRole("button", { name: "Actions for feature/x" }));
    await user.click(await findByRole("menuitem", { name: "Delete branch" }));
    await waitFor(() =>
      expect(calls(a, "git_branches.delete")[0]).toMatchObject({ name: "feature/x" }),
    );
    expect(await findByText("Deleted branch feature/x")).toBeTruthy();
    await user.click(getByRole("button", { name: "Undo" }));
    await waitFor(() =>
      expect(calls(a, "git_branches.create")[0]).toMatchObject({ name: "feature/x", from: C1 }),
    );
  });

  it("creates a tag at a branch head", async () => {
    const a = api({
      "git_refs.update": (i: OpInput) => ({
        refs: [{ ...(i.refs as object[])[0], status: "ok", reason: null, messages: [] }],
      }),
    });
    const { findByRole, user } = renderRoute("/acme/app/production/git?view=tags", { api: a });
    await user.click(await findByRole("button", { name: "New tag" }));
    const dialog = await findByRole("dialog");
    await user.type(within(dialog).getByRole("textbox", { name: "Tag name" }), "v2");
    await user.click(within(dialog).getByRole("button", { name: "Create tag" }));
    await waitFor(() =>
      expect(calls(a, "git_refs.update")[0]).toMatchObject({
        refs: [{ name: "refs/tags/v2", old: "0".repeat(40), new: C2 }],
      }),
    );
  });

  it("compares a branch with an env branch and deploys it", async () => {
    const a = api({
      "git_branches.promote": () => ({
        status: "ok",
        messages: ["deployed"],
        deploy_request_id: null,
      }),
    });
    const { findByRole, user } = renderRoute(
      "/acme/app/production/git?view=compare&base=env%2Fproduction&head=feature%2Fx",
      { api: a },
    );
    expect(await findByRole("region", { name: "Commits" })).toBeTruthy();
    expect(await findByRole("table", { name: "Changes in scripts/a.ts" })).toBeTruthy();
    expect(calls(a, "git.log").some((c) => c.until === "env/production")).toBe(true);
    await user.click(await findByRole("button", { name: "Deploy to production" }));
    await waitFor(() =>
      expect(calls(a, "git_branches.promote")[0]).toMatchObject({
        env_id: "env_production",
        from: "feature/x",
      }),
    );
  });
});
