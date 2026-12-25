import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, posix } from "node:path";
import { describe, expect, it } from "vitest";
import { type Built, buildSite, writeSite } from "../app/content/build.ts";
import { makeHighlighter } from "../app/content/highlight.ts";
import { renderMarkdown } from "../app/content/markdown.ts";
import { buildNav, readmeLinks } from "../app/content/nav.ts";
import { pruneNav } from "../app/content/nav-prune.ts";
import { pagePath } from "../app/content/store.server.ts";
import { listDocs, parseMeta, pathOf } from "../app/content/tree.ts";
import type { NavItem } from "../app/content/types.ts";
import { configScript, readFeatures } from "../app/features.ts";

const fixtures = join(import.meta.dirname, "fixtures");
const repoRoot = join(fixtures, "site");
const build = (extra: Partial<Parameters<typeof buildSite>[0]> = {}) =>
  buildSite({
    repoRoot,
    openapi: join(repoRoot, "openapi.json"),
    hooks: join(repoRoot, "hooks.json"),
    ...extra,
  });

let cached: Promise<Built> | null = null;
const site = () => {
  cached ??= build();
  return cached;
};
const page = async (path: string) => {
  const p = (await site()).pages.find((x) => x.path === path);
  if (!p) throw new Error(`no page ${path}`);
  return p;
};

describe("page tree", () => {
  it("lists the markdown files without plan/ and spikes/, and maps them to site paths", () => {
    expect(listDocs(join(repoRoot, "docs"))).not.toContain("plan/notes.md");
    expect(listDocs(join(repoRoot, "docs"))).toContain("guides/hosting/docker.md");
    expect(pathOf("README.md")).toBe("");
    expect(pathOf("guides/README.md")).toBe("guides");
    expect(pathOf("guides/hosting/docker.md")).toBe("guides/hosting/docker");
    expect(pathOf("reference/api/flags/flags.list.md")).toBe("reference/api/flags/flags.list");
  });

  it("reads the first-line ket metadata and refuses unknown keys", () => {
    expect(
      parseMeta("<!-- ket: aliases=guides/old.md,x/README.md order=3 hidden -->\n# T"),
    ).toEqual({
      aliases: ["guides/old", "x"],
      order: 3,
      hidden: true,
    });
    expect(parseMeta("# No metadata")).toEqual({ aliases: [], order: null, hidden: false });
    expect(() => parseMeta("<!-- ket: hiden -->", "a.md")).toThrow(
      /a\.md: bad ket metadata "hiden"/,
    );
  });

  it("normalizes URL paths", () => {
    expect(pagePath("/guides/install/")).toBe("guides/install");
    expect(pagePath("README")).toBe("");
    expect(pagePath("guides/README")).toBe("guides");
    expect(pagePath("guides/index")).toBe("guides");
  });
});

describe("navigation", () => {
  it("takes tabs from the home README and pages from each folder's README, in order", async () => {
    const { site: s } = await site();
    expect(s.tabs).toEqual([
      { title: "Guides", path: "guides", description: "running it" },
      { title: "Reference", path: "reference", description: "every API" },
    ]);
    const guides = s.nav.guides;
    expect(guides.map((i) => i.title)).toEqual(["Install", "Hosting", "Callouts", "Unlisted page"]);
    // the folder link nests that folder; the second link of the item is inside it, so it shows once
    expect(guides[1].children?.map((i) => i.path)).toEqual(["guides/hosting/docker"]);
    expect(guides[0].section).toBe("Start here");
    // hidden pages stay out, unlisted ones are appended to their folder
    expect(JSON.stringify(guides)).not.toContain("guides/secret");
    expect(s.order.guides).toEqual([
      "guides",
      "guides/install",
      "guides/hosting",
      "guides/hosting/docker",
      "guides/callouts",
      "guides/unlisted",
    ]);
  });

  it("reads list sections and tables, using the page title where the link text is a file name", async () => {
    const { site: s } = await site();
    expect(s.nav.reference).toEqual([
      { title: "REST", path: "reference/api", section: "Generated" },
      { title: "Configuration", path: "reference/config", section: "Hand-written" },
    ]);
    expect(readmeLinks("- [A](a.md): first\n  - [B](b.md)\n")).toEqual([
      { href: "a.md", title: "A", description: "first", section: undefined },
      { href: "b.md", title: "B", description: "", section: undefined },
    ]);
  });

  it("assigns pages to tabs and keeps aliases", async () => {
    const { site: s } = await site();
    expect(s.pages["guides/hosting/docker"].tab).toBe("guides");
    expect(s.pages["guides/secret"].tab).toBe("guides");
    expect(s.pages[""].tab).toBeNull();
    expect(s.pages["reference/api"].generated).toBe(true);
    expect(s.aliases).toEqual({
      "guides/setup": "guides/install",
      "guides/servers": "guides/hosting",
    });
  });

  it("keeps a page in its own folder's tab when an earlier tab links to it", () => {
    const docs: Record<string, string> = {
      "README.md": "- [Hosting](hosting/README.md)\n- [Admin](admin/README.md)\n",
      "hosting/README.md": "- [Alerts](../admin/alerts.md)\n- [Stray](../other/stray.md)\n",
      "admin/README.md": "- [Alerts](alerts.md)\n",
      "admin/alerts.md": "",
      "other/stray.md": "",
    };
    const { tabOf } = buildNav({
      files: Object.keys(docs),
      text: (f) => docs[f],
      title: (f) => f,
      order: () => null,
      hidden: () => false,
      resolve: (from, href) => posix.join(posix.dirname(from), href),
    });
    expect(tabOf.get("admin/alerts.md")).toBe("admin");
    expect(tabOf.get("other/stray.md")).toBe("hosting");
  });

  it("keeps large groups off the current branch as links", () => {
    const many = (n: number, prefix: string): NavItem[] =>
      Array.from({ length: n }, (_, i) => ({ title: `${prefix}${i}`, path: `${prefix}${i}` }));
    const nav: NavItem[] = [
      { title: "Small", path: "s", children: many(3, "s/") },
      {
        title: "Big",
        path: "b",
        children: [{ title: "Tag", path: "b/t", children: many(80, "b/t/") }],
      },
      {
        title: "Other",
        path: "o",
        children: [{ title: "T2", path: "o/t", children: many(5, "o/t/") }],
      },
    ];
    const pruned = pruneNav(nav, "b/t/7");
    expect(pruned[0].children).toHaveLength(3);
    expect(pruned[1].children?.[0].children).toHaveLength(80);
    expect(pruned[2].children?.[0]).toEqual({ title: "T2", path: "o/t", more: true });
    expect(pruneNav(nav, "s/1")[1]).toEqual({ title: "Big", path: "b", more: true });
  });
});

describe("rendering", () => {
  it("builds the fixture site without problems", async () => {
    const built = await site();
    expect(built.errors).toEqual([]);
    expect(built.assets).toEqual(["docs/img/logo.svg"]);
  });

  it("renders GitHub alerts as callouts", async () => {
    const { html } = await page("guides/callouts");
    expect(html).toContain('<div class="callout callout-tip" role="note">');
    expect(html).toMatch(/<p class="callout-title"><svg[^>]*callout-icon[\s\S]*?<\/svg>Tip<\/p>/);
    expect(html).toContain("<p>Keep it <strong>short</strong>.</p>");
    expect(html).toContain('<div class="callout callout-warning" role="note">');
    expect(html).toContain("<blockquote>");
    expect(html).not.toContain("[!TIP]");
  });

  it("groups consecutive tab fences, keeps tryit fences and marks lines", async () => {
    const { html } = await page("guides/install");
    expect(html).toContain('<figure class="code code-tabs" data-tabs="">');
    expect(html).toMatch(
      /role="tab" id="tab-1-0" aria-selected="true" aria-controls="tabpanel-1-0"[^>]*>npm<\/button>/,
    );
    expect(html).toMatch(
      /<div role="tabpanel" id="tabpanel-1-1" aria-labelledby="tab-1-1" hidden>/,
    );
    expect(html).toContain('data-tryit-op="flags.list"');
    expect(html).toContain('<span class="code-label">flags.list</span>');
    expect(html).toMatch(/<span class="line hl">.*two/);
    expect(html).toContain('class="c-k"');
    expect(html).not.toContain("--code-");
  });

  it("rewrites links to site paths, publishes images and drops links outside the site without a repo URL", async () => {
    const { html } = await page("guides/install");
    expect(html).toContain('<a href="/docs/guides/hosting">hosting</a>');
    expect(html).toContain('<a href="/docs/guides/callouts#tip-section">a tip</a>');
    expect(html).toContain('<a href="#packages">this section</a>');
    expect(html).toContain("Then the compose file, the plan and");
    expect(html).toContain('src="/docs/_files/docs/img/logo.svg"');
    expect(html).toContain(
      '<p align="center"><img src="/docs/_files/docs/img/logo.svg" alt="Logo" width="40"></p>',
    );
    // unknown raw tags show as text, like GitHub's sanitizer keeps their words
    expect(html).toContain("Set it per &#x3C;env> and call it.");
  });

  it("links into the repository when DOCS_REPO_URL is set, and honours DOCS_BASE", async () => {
    const built = await build({
      repoUrl: "https://github.com/o/ket",
      ref: "release/1.0",
      base: "/",
    });
    const html = built.pages.find((p) => p.path === "guides/install")?.html ?? "";
    expect(html).toContain(
      'href="https://github.com/o/ket/blob/release/1.0/deploy/compose.yml" rel="noopener"',
    );
    expect(html).toContain('href="https://github.com/o/ket/blob/release/1.0/docs/plan/notes.md"');
    expect(html).toContain('<a href="/guides/hosting">hosting</a>');
  });

  it("builds the TOC from h2 and h3 with GitHub slugs and self-links on headings", async () => {
    const p = await page("guides/callouts");
    expect(p.toc).toEqual([
      { id: "tip-section", title: "Tip section", depth: 2 },
      { id: "deeper-code-heading", title: "Deeper code heading", depth: 3 },
    ]);
    expect(p.html).toContain(
      '<h2 id="tip-section"><a href="#tip-section" class="heading-link">Tip section</a></h2>',
    );
    expect(p.title).toBe("Callouts");
  });

  it("uses the same heading anchors as Ket.Docs sections (shared fixture)", async () => {
    const { cases } = JSON.parse(readFileSync(join(fixtures, "slugs.json"), "utf8")) as {
      cases: [string, string][];
    };
    const md = cases.map(([h]) => `## ${h}\n\nx\n`).join("\n");
    const env = {
      base: "/docs",
      pages: new Set(["a.md"]),
      exists: () => false,
      isDir: () => false,
      repoUrl: null,
      ref: "HEAD",
      highlighter: await makeHighlighter([]),
    };
    const r = await renderMarkdown("a.md", md, env);
    expect(r.toc.map((t) => t.id)).toEqual(cases.map(([, slug]) => slug));
  });

  it("never lets script through raw HTML or link schemes", async () => {
    const env = {
      base: "/docs",
      pages: new Set(["a.md"]),
      exists: () => false,
      isDir: () => false,
      repoUrl: null,
      ref: "HEAD",
      highlighter: await makeHighlighter([]),
    };
    const html = async (md: string) => (await renderMarkdown("a.md", md, env)).html;
    for (const md of [
      '<div>\n<img/src="x"/onerror="alert(1)">\n</div>\n',
      "<div>\n<img src=x onerror=alert(1)\n",
      "<div>\n<a href='https://x.dev/\"onmouseover=\"alert(1)'>x</a>\n</div>\n",
    ])
      expect(await html(md)).not.toMatch(/<img|<[^>]*[\s"'/]on\w+\s*=\s*["']?alert/);
    const r = await renderMarkdown(
      "a.md",
      "[x](javascript:alert(1)) [y](JaVaScRiPt:alert(1))",
      env,
    );
    expect(r.html).not.toMatch(/javascript:/i);
    expect(r.errors).toHaveLength(2);
    expect(await html("<div>\n<p align=center>a < b</p>\n</div>\n")).toContain(
      "<p align=center>a &lt; b</p>",
    );
    expect(await html("[m](mailto:a@b.c) [h](https://x.dev)")).toContain('href="mailto:a@b.c"');
  });

  it("shows an index page's link list as cards, any other list as a list", async () => {
    const env = {
      base: "/docs",
      pages: new Set(["README.md", "a.md", "b.md"]),
      exists: () => false,
      isDir: () => false,
      repoUrl: null,
      ref: "HEAD",
      highlighter: await makeHighlighter([]),
    };
    const list = "- [A](a.md): runs `x` fast\n- [B](b.md)\n";
    const index = (await renderMarkdown("README.md", list, env)).html;
    expect(index).toContain('<ul class="cards">');
    expect(index).toContain(
      '<a href="/docs/a" class="card"><span class="card-title">A</span><span class="card-desc">Runs <code>x</code> fast</span></a>',
    );
    expect(index).toContain('<a href="/docs/b" class="card"><span class="card-title">B</span></a>');
    expect((await renderMarkdown("a.md", list, env)).html).not.toContain("cards");
    const mixed = "- [A](a.md): see [B](b.md)\n- plain\n";
    expect((await renderMarkdown("README.md", mixed, env)).html).not.toContain("cards");
  });

  it("writes markdown twins with absolute links and without the metadata line", async () => {
    const built = await build({ publicUrl: "https://docs.example.com" });
    const md = built.pages.find((p) => p.path === "guides/install")?.md ?? "";
    expect(md.startsWith("# Install Ket")).toBe(true);
    expect(md).toContain("[hosting](https://docs.example.com/docs/guides/hosting.md)");
    expect(md).toContain("[a tip](https://docs.example.com/docs/guides/callouts.md#tip-section)");
    expect(md).toContain("[this section](#packages)");
    expect(md).toContain("![Logo](https://docs.example.com/docs/_files/docs/img/logo.svg)");
    expect(md).toContain('```tryit op=flags.list\n{"env_id": "env_1"}\n```');
    expect(built.pages.find((p) => p.path === "")?.md).toContain(
      "(https://docs.example.com/docs/guides.md)",
    );
  });

  it("writes site.json and one file per page", async () => {
    const out = mkdtempSync(join(tmpdir(), "ket-docs-"));
    try {
      writeSite(await site(), join(out, "data"), join(out, "files"), repoRoot);
      const s = JSON.parse(readFileSync(join(out, "data", "site.json"), "utf8"));
      expect(Object.keys(s.pages)).toContain("guides/hosting/docker");
      expect(JSON.parse(readFileSync(join(out, "data", "pages", "index.json"), "utf8")).title).toBe(
        "Fixture docs",
      );
      expect(
        JSON.parse(readFileSync(join(out, "data", "pages", "guides.json"), "utf8")).title,
      ).toBe("Guides");
      expect(readFileSync(join(out, "files", "docs", "img", "logo.svg"), "utf8")).toContain("<svg");
    } finally {
      rmSync(out, { recursive: true, force: true });
    }
  });
});

describe("content problems fail the build", () => {
  const broken = async (files: Record<string, string>) => {
    const root = mkdtempSync(join(tmpdir(), "ket-docs-bad-"));
    try {
      for (const [f, text] of Object.entries(files)) {
        const p = join(root, "docs", f);
        mkdirSync(join(p, ".."), { recursive: true });
        writeFileSync(p, text);
      }
      return (
        await buildSite({
          repoRoot: root,
          openapi: join(repoRoot, "openapi.json"),
          hooks: join(repoRoot, "hooks.json"),
        })
      ).errors;
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  };

  it("reports broken links, anchors, aliases and tryit targets", async () => {
    const errors = await broken({
      "README.md": "# Home\n\n[gone](gone.md) [bad anchor](a.md#nope) [ok](a.md#title)\n",
      "a.md":
        "<!-- ket: aliases=README.md -->\n# Title\n\n```tryit op=flags.nope\n{}\n```\n\n```tryit hook=ai.onRequest.initialPickModel.background\nexport default () => {};\n```\n",
      "b.md": "<!-- ket: aliases=old.md -->\n# B\n",
      "c.md": "<!-- ket: aliases=old.md -->\n# C\n",
    });
    expect(errors).toEqual(
      expect.arrayContaining([
        "README.md: link gone.md: no such page",
        "README.md: link a.md#nope: no such anchor",
        "a.md: tryit fence: no such Op flags.nope",
        'a.md: alias "" is an existing page',
        'c.md: alias "old" is also an alias of "b"',
      ]),
    );
    expect(errors).toHaveLength(5);
  });
});

describe("feature switches", () => {
  it("reads DOCS_FEATURE_* with defaults", () => {
    const f = readFeatures({
      DOCS_FEATURE_COPY: "off",
      DOCS_FEATURE_FEEDBACK: "on",
      DOCS_FEATURE_SEARCH: "maybe",
    });
    expect(f.copy).toBe(false);
    expect(f.feedback).toBe(true);
    expect(f.search).toBe(true);
    expect(f.edit).toBe(false);
    expect(readFeatures({ DOCS_EDIT_URL: "https://x/{path}" }).edit).toBe(true);
    expect(readFeatures({ DOCS_TARGET: "static" }).mcp).toBe(false);
  });

  it("renders _config.js with the switches, the js class and the stored theme", () => {
    const js = configScript({
      features: readFeatures({}),
      publicUrl: "</script>",
      version: "latest",
    });
    expect(js).toContain('"open_in":true');
    expect(js).toContain("\\u003c/script>");
    expect(js).toContain('d.classList.add("js")');
    expect(js).toContain('localStorage.getItem("ket-docs:theme")');
  });
});
