import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import MiniSearch from "minisearch";
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it, vi } from "vitest";
import { Highlighted, loadEngine } from "../app/components/search.tsx";
import { buildSite, writeSite } from "../app/content/build.ts";
import type { RefData } from "../app/content/reference.ts";
import {
  buildIndex,
  INDEX_OPTIONS,
  loadIndex,
  parseQuery,
  runSearch,
} from "../app/content/search.ts";
import { searchDocs, sections, textOf } from "../app/content/search-index.ts";
import type { PageData } from "../app/content/types.ts";

const page = (p: Partial<PageData> & Pick<PageData, "path" | "file" | "html">): PageData => ({
  title: p.path,
  description: "",
  tab: null,
  generated: false,
  hidden: false,
  toc: [],
  md: "",
  source: { path: `docs/${p.file}` },
  ...p,
});

const pages: PageData[] = [
  page({
    path: "guides/alerts",
    file: "guides/alerts.md",
    title: "Alerts",
    tab: "guides",
    html: `<h1>Alerts</h1><p>Alerts notify you.</p><h2 id="thresholds"><a href="#thresholds">Thresholds</a></h2><p>A threshold fires when the error rate &gt; 5%.</p><figure class="code"><figcaption><span>ts</span><button aria-label="Copy code"><svg><path/></svg></button></figcaption><pre><code>ket.alerts.create()</code></pre></figure><h3 id="quiet-hours">Quiet hours</h3><p>No pages at night.</p>`,
  }),
  page({
    path: "guides/secret",
    file: "guides/secret.md",
    title: "Secret",
    tab: "guides",
    hidden: true,
    html: "<h1>Secret</h1><p>hidden thresholds</p>",
  }),
  page({
    path: "guides/long",
    file: "guides/long.md",
    title: "Long",
    tab: "guides",
    html: `<h1>Long</h1><p>${"word ".repeat(1000)}</p>`,
  }),
  page({
    path: "reference/api/flags/flags.list",
    file: "reference/api/flags/flags.list.md",
    title: "flags.list",
    tab: "reference",
    generated: true,
    html: "<h1>flags.list</h1>",
  }),
  page({
    path: "reference/api/flags",
    file: "reference/api/flags/README.md",
    title: "Flags",
    tab: "reference",
    generated: true,
    toc: [{ id: "flags-list", title: "flags.list", depth: 2 }],
    html: "<h1>Flags</h1>",
  }),
  page({
    path: "reference/hooks",
    file: "reference/hooks.md",
    title: "Hooks",
    tab: "reference",
    generated: true,
    html: '<h1>Hooks</h1><h3 id="ai.onRequest.initialPickModel">x</h3>',
  }),
  page({
    path: "reference/env-vars",
    file: "reference/env-vars.md",
    title: "Environment variables",
    tab: "reference",
    generated: true,
    html: '<h1>Environment variables</h1><a id="ket_docs_upstream"></a>',
  }),
  page({
    path: "reference/bill-toml",
    file: "reference/bill-toml.md",
    title: "bill.toml",
    tab: "reference",
    html: '<h1>bill.toml</h1><p>The install file.</p><a id="top-name"></a>',
  }),
  page({
    path: "reference/scripts/globals",
    file: "reference/scripts/globals.md",
    title: "Globals",
    tab: "reference",
    generated: true,
    html: '<h1>Globals</h1><h2 id="utils">utils</h2><div id="utils.sha256"></div>',
  }),
  page({
    path: "reference/webhook-events",
    file: "reference/webhook-events.md",
    title: "Webhook events",
    tab: "reference",
    generated: true,
    html: '<h1>Webhook events</h1><h3 id="flag.updated">x</h3>',
  }),
];

const ref: RefData = {
  schemas: { FlagFilter: { properties: { search: {}, archived: {} } } },
  ops: new Map([
    [
      "flags.list",
      {
        id: "flags.list",
        tag: "flags",
        method: "GET",
        path: "/api/v1/envs/{env_id}/flags",
        op: {
          summary: "List the flags of an environment",
          parameters: [{ name: "env_id" }, { name: "limit" }],
          requestBody: {
            content: {
              "application/json": { schema: { $ref: "#/components/schemas/FlagFilter" } },
            },
          },
        },
      },
    ],
  ]),
  tools: new Map(),
  toolOf: new Map([["flags.list", { name: "flags_list" }]]),
  hooks: [
    {
      id: "ai.onRequest.initialPickModel",
      api: "ai.onRequest.initialPickModel",
      fires: "before the model is picked",
      ctx_schema: "AiRequestContext",
    },
    { id: "events.trigger", api: "events.event(name).trigger", fires: "after WAL ack" },
  ],
  script: {
    globals: [
      {
        name: "utils",
        signature: "const utils: Ket.Utils",
        doc: "Helpers for scripts. Pure functions only.",
        members: [
          { name: "sha256", signature: "sha256(s: string): string", doc: "Hex SHA-256 of `s`." },
          { name: "uuid", signature: "uuid(): string" },
        ],
      },
    ],
  },
  webhooks: {
    events: [{ type: "flag.updated", scope: "environment", description: "A flag changed." }],
  },
  errors: new Map(),
  config: [
    {
      name: "KET_DOCS_UPSTREAM",
      group: "Docs",
      type: "URL",
      meaning: "the `ket-docs` container to stream `/docs` to",
    },
    { name: "KET_MISSING", group: "Docs", type: "string", meaning: "not on the page" },
  ],
  bill: { keys: [{ table: "", key: "name", type: "string", text: "the install name" }] },
};

const docs = searchDocs(pages, ref);
const index = loadIndex(buildIndex(docs));
const find = (q: string, f = {}) => runSearch(index, q, f);

it("the packed index holds every posting MiniSearch does", () => {
  const ms = new MiniSearch(INDEX_OPTIONS);
  ms.addAll(docs);
  const plain = JSON.stringify(ms);
  expect(index.toJSON()).toEqual(MiniSearch.loadJSON(plain, INDEX_OPTIONS).toJSON());
  expect(buildIndex(docs).length).toBeLessThan(plain.length);
});

describe("html to sections", () => {
  it("drops code captions, buttons and icons and decodes entities", () => {
    expect(
      textOf(
        "<p>a &gt; b &amp; &#x27;c&#39;</p><figcaption>ts<button>Copy</button></figcaption><pre>x</pre>",
      ),
    ).toBe("a > b & 'c' x");
  });

  it("splits at h2 and h3 with their ids, h3 under its h2", () => {
    const s = sections(pages[0].html);
    expect(s.map((x) => [x.anchor, x.title, x.parent])).toEqual([
      ["", "", ""],
      ["thresholds", "Thresholds", ""],
      ["quiet-hours", "Quiet hours", "Thresholds"],
    ]);
    expect(s[1].text).toBe("A threshold fires when the error rate > 5%. ket.alerts.create()");
  });

  it("leaves code blocks out of a section's snippet text", () => {
    const [s] = sections(
      "<pre><code>interface FlagsApi { flag(): void }</code></pre><p>Reads flags.</p>",
    );
    expect(s.text).toBe("interface FlagsApi { flag(): void } Reads flags.");
    expect(s.prose).toBe("Reads flags.");
  });
});

describe("search documents", () => {
  it("has a document per prose section and per reference entry, without hidden pages", () => {
    const ids = docs.map((d) => `${d.kind} ${d.path}#${d.anchor}`);
    expect(ids).toEqual(
      expect.arrayContaining([
        "page guides/alerts#",
        "page guides/alerts#thresholds",
        "page guides/alerts#quiet-hours",
        "op reference/api/flags/flags.list#",
        "page reference/api/flags#",
        "hook reference/hooks#ai.onRequest.initialPickModel",
        "util reference/scripts/globals#utils",
        "util reference/scripts/globals#utils.sha256",
        "event reference/webhook-events#flag.updated",
        "env reference/env-vars#ket_docs_upstream",
        "bill reference/bill-toml#top-name",
      ]),
    );
    expect(ids.some((i) => i.includes("guides/secret"))).toBe(false);
    expect(new Set(docs.map((d) => d.id)).size).toBe(docs.length);
  });

  it("points an entry the page does not render at the page top", () => {
    expect(docs.find((d) => d.title === "events.trigger")?.anchor).toBe("");
    expect(docs.find((d) => d.title === "KET_MISSING")?.anchor).toBe("");
  });

  it("indexes an Op by its name, method, path, MCP tool and parameter names", () => {
    const op = docs.find((d) => d.kind === "op");
    expect(op).toMatchObject({
      title: "flags.list",
      tab: "reference",
      snippet: "List the flags of an environment",
    });
    expect(op?.headings).toBe("GET /api/v1/envs/{env_id}/flags flags flags_list");
    expect(op?.body).toBe("List the flags of an environment env_id limit search archived");
  });

  it("uses a script global's first doc sentence as its snippet, never its declaration", () => {
    expect(docs.find((d) => d.title === "utils")?.snippet).toBe("Helpers for scripts.");
    expect(docs.find((d) => d.title === "utils.uuid")?.snippet).toBe("");
  });

  it("caps a section at 400 words and its snippet at 160 characters", () => {
    const long = docs.find((d) => d.path === "guides/long");
    expect(long?.body.split(" ")).toHaveLength(400);
    expect(long?.snippet.length).toBeLessThanOrEqual(160);
    expect(long?.snippet.endsWith("…")).toBe(true);
  });
});

describe("runSearch", () => {
  it("finds a guide section, an Op by operationId, a hook and an env var, exact names first", () => {
    expect(find("threshold")[0]).toMatchObject({ path: "guides/alerts", anchor: "thresholds" });
    expect(find("flags.list")[0]).toMatchObject({
      kind: "op",
      path: "reference/api/flags/flags.list",
    });
    expect(find("flags_list")[0].kind).toBe("op");
    expect(find("initialPickModel")[0]).toMatchObject({
      kind: "hook",
      anchor: "ai.onRequest.initialPickModel",
    });
    expect(find("KET_DOCS_UPSTREAM")[0]).toMatchObject({
      kind: "env",
      anchor: "ket_docs_upstream",
    });
    expect(find("utils.sha256")[0].anchor).toBe("utils.sha256");
  });

  it("matches prefixes and typos, and falls back to any term", () => {
    expect(find("thresh")[0].anchor).toBe("thresholds");
    expect(find("tresholds")[0].anchor).toBe("thresholds");
    expect(find("quiet zzzz")[0].anchor).toBe("quiet-hours");
  });

  it("filters by tab and kind, limits, and returns nothing for a blank query", () => {
    expect(find("flags", { kind: "op" }).every((h) => h.kind === "op")).toBe(true);
    expect(find("threshold", { tab: "reference" })).toEqual([]);
    expect(find("flags", { limit: 1 })).toHaveLength(1);
    expect(find("   ")).toEqual([]);
  });

  it("returns the matched terms for highlighting", () => {
    expect(find("threshold")[0].terms).toContain("threshold");
  });
});

describe("parseQuery", () => {
  it("reads the parameters with defaults", () => {
    expect(parseQuery(new URLSearchParams("q=x&kind=op&tab=guides"), 10)).toEqual({
      query: { q: "x", version: null, tab: "guides", kind: "op", limit: 10 },
    });
  });

  it("names every bad field", () => {
    expect(
      parseQuery(new URLSearchParams(`q=${"x".repeat(201)}&kind=nope&limit=99&version=../x`), 10),
    ).toEqual({
      errors: {
        q: "at most 200 characters",
        kind: "unknown kind",
        limit: "an integer from 1 to 50",
        version: "not a version",
      },
    });
  });
});

describe("the build", () => {
  it("indexes the fixture site and writes search.json next to site.json", async () => {
    const repoRoot = join(import.meta.dirname, "fixtures", "site");
    const built = await buildSite({
      repoRoot,
      openapi: join(repoRoot, "openapi.json"),
      hooks: join(repoRoot, "hooks.json"),
    });
    const indexed = new Set(built.search.map((d) => d.path));
    for (const p of built.pages) expect(indexed.has(p.path)).toBe(!p.hidden);
    for (const d of built.search) {
      const p = built.pages.find((x) => x.path === d.path);
      if (d.anchor) expect(p?.html).toContain(` id="${d.anchor}"`);
    }
    const out = mkdtempSync(join(tmpdir(), "ket-docs-search-"));
    try {
      writeSite(built, join(out, "data"), join(out, "files"), repoRoot);
      const idx = loadIndex(readFileSync(join(out, "data", "search.json"), "utf8"));
      expect(idx.documentCount).toBe(built.search.length);
    } finally {
      rmSync(out, { recursive: true, force: true });
    }
  });
});

describe("identifier queries", () => {
  it("rank titles that start with the query first", () => {
    const noise = {
      ...docs[0],
      id: "noise",
      title: "Ket docs upstream",
      headings: "Ket docs upstream",
      body: "ket docs upstream ".repeat(5),
    };
    const idx = loadIndex(buildIndex([...docs, noise]));
    expect(runSearch(idx, "ket docs")[0].title).toBe("Ket docs upstream");
    expect(runSearch(idx, "KET_DOCS")[0].title).toBe("KET_DOCS_UPSTREAM");
  });
});

describe("the dialog's engine", () => {
  it("loads one index per version and retries a failed one", async () => {
    const urls: string[] = [];
    let fail = true;
    vi.stubGlobal("fetch", async (url: string) => {
      urls.push(url);
      if (url.endsWith("broken.json") && fail) return new Response("", { status: 500 });
      return new Response(buildIndex(docs));
    });
    try {
      const a = await loadEngine("v1");
      expect(await loadEngine("v1")).toBe(a);
      expect(await loadEngine("v2")).not.toBe(a);
      await expect(loadEngine("broken")).rejects.toThrow("search index 500");
      fail = false;
      await loadEngine("broken");
      expect(urls.map((u) => u.replace(/^.*\//, ""))).toEqual([
        "v1.json",
        "v2.json",
        "broken.json",
        "broken.json",
      ]);
    } finally {
      vi.unstubAllGlobals();
    }
  });
});

describe("highlighting", () => {
  it("marks terms at word starts only, joining the parts of a snake_case name", () => {
    const html = (text: string, terms: string[]) =>
      renderToStaticMarkup(createElement(Highlighted, { text, terms }));
    expect(html("KET_PUBLIC_URL", ["ket", "public"])).toBe("<mark>KET_PUBLIC</mark>_URL");
    expect(html("FlagKey", ["flag"])).toBe("<mark>Flag</mark>Key");
    expect(html("a FlagKey", ["key"])).toBe("a FlagKey");
  });
});
