// Screenshot fixtures of the git repo page (08 §13, Milestone F): home, a directory, a file, a Markdown file, blame,
// the editor, history, a commit (split), branches, tags, compare and upload. Deterministic data relative to "now".
import type { Fixture, Shot } from "./shots.manifest";

const ago = (mins: number) => new Date(Date.now() - mins * 60_000).toISOString();
const sha = (c: string) => c.repeat(40);
const ada = (m: number) => ({ name: "Ada Lovelace", email: "ada@example.com", time: ago(m) });
const grace = (m: number) => ({ name: "Grace Hopper", email: "grace@example.com", time: ago(m) });
const commit = (
  c: string,
  message: string,
  who: ReturnType<typeof ada>,
  parents: string[] = [],
) => ({
  sha: sha(c),
  tree: sha("f"),
  parents,
  author: who,
  committer: who,
  message,
});

const COMMITS = [
  commit("a", "Deploy welcome-email v4 to production (canary 25 %)\n", ada(25), [sha("b")]),
  commit(
    "b",
    "Plan-aware welcome copy and a shared template helper\n\nMoves the HTML into lib/template.ts.",
    grace(190),
    [sha("c")],
  ),
  commit("c", "Crash triage: page on-call only for escalating issues\n", ada(1500), [sha("d")]),
  commit("d", "Add churn score (Elixir) with a weekly cron\n", grace(2900), [sha("e")]),
  commit("e", "Initial project layout\n", grace(8700)),
];

const README = `# Acme app scripts

Hooks and jobs of the **Mobile app** project. Each script lives in \`scripts/<slug>/\`; a commit to \`env/<env>\` deploys it, exactly like a \`git push\`.

| Script | Hook | Owner |
| --- | --- | --- |
| [welcome-email](scripts/welcome-email/index.ts) | \`user.signup\` | Growth |
| [crash-triage](scripts/crash-triage) | \`crash.report\` | Mobile |

## Working on a script

1. Branch off \`main\` (or edit in place on the repository page).
2. Open a deploy request into \`env/staging\`, then promote to production.
`;

const INDEX_TS = `import { render } from "./lib/template";

export default {
  async "user.signup"(event, ctx) {
    const user = await ctx.users.get(event.distinct_id);
    if (!user?.email) return;
    const plan = user.properties.plan ?? "free";
    await ctx.mail.send({
      to: user.email,
      subject: plan === "free" ? "Welcome to Acme" : "Welcome to Acme Pro",
      html: render("welcome", { name: user.name ?? "there", plan }),
    });
  },
};
`;

const ROOT = [
  ["scripts", "tree", "b"],
  [".ket", "tree", "e"],
  ["README.md", "blob", "b"],
  ["ket.json", "blob", "e"],
  ["package.json", "blob", "d"],
] as const;
const SCRIPTS = [
  ["welcome-email", "tree", "a"],
  ["crash-triage", "tree", "c"],
  ["churn-score", "tree", "d"],
  ["legacy-import-of-every-historical-event-from-the-old-tracker", "tree", "e"],
] as const;

const refs = {
  refs: [
    ["env/production", "a"],
    ["env/staging", "b"],
    ["main", "b"],
    ["feature/plan-aware-welcome", "b"],
    ["release/2026-11", "c"],
    ["ada-lovelace-patch-1", "d"],
  ]
    .map(([b, c], i) => ({
      name: `refs/heads/${b}`,
      sha: sha(c),
      updated_by: i % 2 ? "Grace Hopper" : "Ada Lovelace",
      updated_at: ago(25 + i * 300),
    }))
    .concat(
      [
        ["v1.2.0", "c"],
        ["v1.1.0", "e"],
      ].map(([tg, c], i) => ({
        name: `refs/tags/${tg}`,
        sha: sha(c),
        updated_by: "Ada Lovelace",
        updated_at: ago(1500 + i * 9000),
      })),
    )
    .concat([
      {
        name: "refs/ket/deployed/production",
        sha: sha("a"),
        updated_by: "Ket",
        updated_at: ago(25),
      },
      {
        name: "refs/ket/deployed/staging",
        sha: sha("c"),
        updated_by: "Ket",
        updated_at: ago(1500),
      },
    ]),
  next: null,
};

const DIFF = {
  commit: COMMITS[1],
  base: sha("c"),
  additions: 9,
  deletions: 3,
  truncated: false,
  files: [
    {
      path: "scripts/welcome-email/index.ts",
      status: "modified",
      binary: false,
      too_large: false,
      additions: 4,
      deletions: 3,
      hunks: [
        {
          old_start: 1,
          old_lines: 9,
          new_start: 1,
          new_lines: 10,
          lines: [
            '+import { render } from "./lib/template";',
            "+",
            " export default {",
            '   async "user.signup"(event, ctx) {',
            "     const user = await ctx.users.get(event.distinct_id);",
            "-    if (!user) return;",
            "+    if (!user?.email) return;",
            "-    const html = `<h1>Hi ${user.name}</h1>`;",
            '-    await ctx.mail.send({ to: user.email, subject: "Welcome", html });',
            '+    const plan = user.properties.plan ?? "free";',
            "   },",
            " };",
          ],
        },
      ],
    },
    {
      path: "scripts/welcome-email/lib/template.ts",
      status: "added",
      binary: false,
      too_large: false,
      additions: 5,
      deletions: 0,
      hunks: [
        {
          old_start: 0,
          old_lines: 0,
          new_start: 1,
          new_lines: 5,
          lines: [
            "+export function render(name: string, vars: Record<string, string>): string {",
            "+  return `<h1>Hi ${vars.name}</h1>`;",
            "+}",
            "+",
            "+// one template per mail",
          ],
        },
      ],
    },
    {
      path: "scripts/welcome-email/header.png",
      status: "added",
      binary: true,
      additions: 0,
      deletions: 0,
    },
  ],
};

const blame = {
  commit: sha("a"),
  path: "scripts/welcome-email/index.ts",
  lines: 15,
  ranges: [
    { start: 1, count: 2, commit: sha("b") },
    { start: 3, count: 4, commit: sha("e") },
    { start: 7, count: 6, commit: sha("b") },
    { start: 13, count: 3, commit: sha("e") },
  ],
  commits: [COMMITS[1], COMMITS[4]],
  truncated: false,
};

export const gitRepoOps: Record<string, Fixture> = {
  // Ket's own repository (shots.forges.ts has the one on a forge)
  "git_source.get": { source: null },
  "git_source.migration_status": { migration: null, plan: null },
  "git_repos.get": {
    default_branch: "main",
    protected: ["main", "release/*"],
    clone_path: "/acme/app.git",
    branches: 4,
    max_branches: 100,
    envs: [
      {
        env_id: "env_production",
        slug: "production",
        branch: "env/production",
        head: sha("a"),
        deployed: sha("a"),
        ahead: 0,
        protected: true,
      },
      {
        env_id: "env_staging",
        slug: "staging",
        branch: "env/staging",
        head: sha("b"),
        deployed: sha("c"),
        ahead: 2,
        protected: false,
        pending_request_id: null,
      },
    ],
  },
  "git_refs.list": refs,
  "git_trees.get": (i: Record<string, unknown>) => {
    const scripts = i.path === "scripts";
    return {
      commit: sha("a"),
      path: i.path ?? "",
      entries: (scripts ? SCRIPTS : ROOT).map(([name, type]) => ({
        name,
        path: scripts ? `scripts/${name}` : name,
        type,
        mode: type === "tree" ? "40000" : "100644",
      })),
    };
  },
  "git_trees.last_commits": (i: Record<string, unknown>) => {
    const list = i.path === "scripts" ? SCRIPTS : ROOT;
    return {
      commit: sha("a"),
      path: i.path ?? "",
      latest: sha("a"),
      entries: list.map(([name, , c]) => ({ name, commit: sha(c) })),
      commits: COMMITS,
      truncated: false,
    };
  },
  "git.log": (i: Record<string, unknown>) => ({
    commits: i.limit === 1 ? [COMMITS[0]] : i.until ? COMMITS.slice(0, 2) : COMMITS,
    next: null,
    ...(i.count ? { total: 128, total_capped: false } : {}),
  }),
  "git_blobs.get": (i: Record<string, unknown>) =>
    String(i.path).endsWith(".md")
      ? { encoding: "utf-8", size: README.length, content: README }
      : String(i.path).endsWith(".png")
        ? { encoding: "base64", size: 70, content: "" }
        : { encoding: "utf-8", size: INDEX_TS.length, content: INDEX_TS },
  "git.blame": blame,
  "git_commits.get": DIFF,
};

const r = (q: string) => `/acme/app/production/git${q}`;
const shot = (name: string, route: string, waitFor?: string): Shot => ({
  area: "git",
  name,
  route,
  ops: gitRepoOps,
  waitFor,
});

export const GIT_SHOTS: Shot[] = [
  shot("home", r(""), "README.md"),
  shot("dir", r("?path=scripts"), "welcome-email"),
  shot("file", r("?path=scripts%2Fwelcome-email%2Findex.ts&view=blob#L5-L7"), "Raw"),
  shot("markdown", r("?path=README.md&view=blob"), "Working on a script"),
  shot("blame", r("?path=scripts%2Fwelcome-email%2Findex.ts&view=blame"), "Initial project layout"),
  shot("edit", r("?ref=main&path=scripts%2Fwelcome-email%2Findex.ts&view=edit"), "Commit changes"),
  shot("upload", r("?ref=main&path=scripts&view=upload"), "Drag files here or choose them"),
  shot("commits", r("?view=commits"), "Initial project layout"),
  shot("commit-split", r(`?view=commit&sha=${sha("b")}&diff=split`), "lib/template.ts"),
  shot("branches", r("?view=branches"), "Default branch"),
  shot("tags", r("?view=tags"), "v1.2.0"),
  shot("compare", r("?view=compare&base=env%2Fproduction&head=main"), "Create deploy request"),
  shot("staging-ahead", "/acme/app/staging/git?ref=env%2Fstaging", "README.md"),
  {
    ...shot("ref-picker", r(""), "README.md"),
    play: async (page) => {
      await page.getByRole("combobox", { name: "Branch or tag" }).first().click();
      await page.getByRole("listbox").waitFor();
    },
  },
];
