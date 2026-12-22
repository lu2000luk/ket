import { mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { headersFile, publishLayout, walk, writeTwins } from "../adapters/layout.ts";
import { routesJson } from "../adapters/pages.ts";
import { vercelConfig } from "../adapters/vercel.ts";
import {
  ASSETS_KEY,
  getPage,
  getSearch,
  getSite,
  getVersionSite,
  getVersions,
  setDataReader,
} from "../app/content/store.server.ts";
import { secure } from "../app/security.ts";

// 30 §12.1, §12.2 (#607): the static hosts' output shaping and the data reader of the function targets.

const tree = (files: Record<string, string>) => {
  const root = mkdtempSync(join(tmpdir(), "ket-docs-targets-"));
  for (const [p, body] of Object.entries(files)) {
    mkdirSync(dirname(join(root, p)), { recursive: true });
    writeFileSync(join(root, p), body);
  }
  return root;
};

describe("publishLayout", () => {
  it("moves the client root below the base and writes 404.html", () => {
    const client = tree({
      "docs/index.html": "home",
      "docs/v/1.2/index.html": "old home",
      "docs/_404/index.html": "<h1>Page not found</h1>",
      "docs/_404.data": "x",
      "assets/entry.js": "js",
      "_search/latest.json": "{}",
      "v/1.2/_files/a.png": "png",
      "index.html": "spa fallback",
      "__spa-fallback.html": "spa fallback",
      _redirects: "/docs/old /docs/new 301\n",
    });
    publishLayout(client, "/docs");
    expect(readdirSync(client).sort()).toEqual(["404.html", "_redirects", "docs"]);
    expect(walk(client).sort()).toEqual([
      "404.html",
      "_redirects",
      "docs/404.html",
      "docs/_search/latest.json",
      "docs/assets/entry.js",
      "docs/index.html",
      "docs/v/1.2/_files/a.png",
      "docs/v/1.2/index.html",
    ]);
    expect(readFileSync(join(client, "404.html"), "utf8")).toContain("Page not found");
    expect(readFileSync(join(client, "docs/index.html"), "utf8")).toBe("home");
    rmSync(client, { recursive: true });
  });

  it("leaves a root base in place", () => {
    const client = tree({
      "index.html": "home",
      "_404/index.html": "nf",
      "assets/entry.js": "js",
    });
    publishLayout(client, "/");
    expect(walk(client).sort()).toEqual(["404.html", "assets/entry.js", "index.html"]);
    rmSync(client, { recursive: true });
  });

  it("fails without the prerendered _404", () => {
    const client = tree({ "docs/index.html": "home" });
    expect(() => publishLayout(client, "/docs")).toThrow(/_404/);
    rmSync(client, { recursive: true });
  });
});

describe("writeTwins", () => {
  it("writes every version's markdown twins and llms files below the base", () => {
    const app = tree({
      ".data/versions.json": JSON.stringify([
        { key: "latest", prefix: "" },
        { key: "1.2", prefix: "v/1.2" },
      ]),
      ".data/latest/site.json": JSON.stringify({
        pages: { "": {}, guides: {} },
        llms: ["llms.txt"],
      }),
      ".data/latest/pages/index.json": JSON.stringify({ md: "# Home" }),
      ".data/latest/pages/guides.json": JSON.stringify({ md: "# Guides" }),
      ".data/latest/llms/llms.txt": "# Ket",
      ".data/1.2/site.json": JSON.stringify({ pages: { guides: {} } }),
      ".data/1.2/pages/guides.json": JSON.stringify({ md: "# Old guides" }),
    });
    const client = join(app, "client");
    writeTwins(app, client, "/docs");
    expect(walk(client).sort()).toEqual([
      "docs/guides.md",
      "docs/index.md",
      "docs/llms.txt",
      "docs/v/1.2/guides.md",
    ]);
    expect(readFileSync(join(client, "docs/v/1.2/guides.md"), "utf8")).toBe("# Old guides");
    rmSync(app, { recursive: true });
  });
});

describe("host files", () => {
  it("routes only the dynamic paths to the Pages function", () => {
    expect(routesJson("/docs")).toEqual({
      version: 1,
      include: ["/docs/mcp", "/docs/api/search", "/docs/search"],
      exclude: [],
    });
    expect(routesJson("/").include).toEqual(["/mcp", "/api/search", "/search"]);
  });

  it("writes security headers and immutable assets", () => {
    const h = headersFile("/docs");
    expect(h).toMatch(/^\/\*\n {2}Content-Security-Policy: default-src 'self'/);
    expect(h).toContain("X-Content-Type-Options: nosniff");
    expect(h).toContain("/docs/assets/*\n  Cache-Control: public, max-age=31536000, immutable");
    for (const p of ["_sections", "next/_sections", "v/:version/_sections"])
      expect(h).toContain(`/docs/${p}/*\n  Cache-Control: public, max-age=31536000, immutable`);
    // the try-it script runner evaluates code in a worker
    expect(h).toMatch(/script-src [^;]*'unsafe-eval'/);
  });

  it("adds security headers to server responses, also immutable ones, keeping their own", () => {
    const own = secure(new Response("x", { headers: { "Referrer-Policy": "no-referrer" } }));
    expect(own.headers.get("Content-Security-Policy")).toMatch(/^default-src 'self'/);
    expect(own.headers.get("X-Content-Type-Options")).toBe("nosniff");
    expect(own.headers.get("Referrer-Policy")).toBe("no-referrer");
    const fetched = Response.redirect("https://docs.example/a", 301);
    expect(secure(fetched).headers.get("X-Content-Type-Options")).toBe("nosniff");
  });

  it("builds the Vercel config: redirects, headers, files, function, 404", () => {
    const c = vercelConfig(
      "/docs",
      [{ from: "/docs/guides/old", to: "/docs/guides/new" }],
      ["docs/index.html", "docs/guides/new/index.html", "docs/guides/new.md", "404.html"],
    );
    expect(c.version).toBe(3);
    expect(c.routes[0]).toEqual({
      src: "^/docs/guides/old/?$",
      status: 301,
      headers: { Location: "/docs/guides/new" },
    });
    const cached = new RegExp(
      c.routes.find((r) => r.headers?.["Cache-Control"]?.includes("immutable"))?.src ?? "$^",
    );
    for (const p of [
      "assets/a-1.js",
      "_sections/reference/hooks.1.json",
      "next/_sections/x.1.json",
    ])
      expect(cached.test(`/docs/${p}`)).toBe(true);
    expect(cached.test("/docs/v/1.2/_sections/reference/hooks.1.json")).toBe(true);
    expect(cached.test("/docs/guides/new")).toBe(false);
    const handles = c.routes.map((r) => r.handle).filter(Boolean);
    expect(handles).toEqual(["filesystem"]);
    const fn = c.routes.find((r) => r.dest?.startsWith("/_ket-docs-api?"));
    const re = new RegExp(fn?.src ?? "$^");
    for (const p of ["/docs/mcp", "/docs/api/search", "/docs/search", "/docs/mcp/"])
      expect(re.test(p)).toBe(true);
    for (const p of ["/docs/mcpx", "/docs/guides/mcp", "/mcp"]) expect(re.test(p)).toBe(false);
    expect(fn?.dest).toBe("/_ket-docs-api?__ket_path=$1");
    expect(c.routes.at(-1)).toEqual({ src: "^/.*$", dest: "/404.html", status: 404 });
    expect(c.overrides).toEqual({
      "docs/index.html": { path: "docs" },
      "docs/guides/new/index.html": { path: "docs/guides/new" },
    });
    for (const r of c.routes) if (r.src) new RegExp(r.src);
  });
});

describe("data reader", () => {
  const site = (version: string, label: string) => ({
    version,
    label,
    base: "/docs",
    tabs: [],
    pages: { "": { title: "Home" }, guides: { title: "Guides" } },
    aliases: {},
    nav: {},
    order: {},
    llms: [],
  });
  const files: Record<string, string> = {
    "versions.json": JSON.stringify([
      { version: "1.4", key: "latest", prefix: "", latest: true },
      { version: "1.2", key: "1.2", prefix: "v/1.2", latest: false },
    ]),
    "latest/site.json": JSON.stringify(site("latest", "1.4")),
    "latest/pages/guides.json": JSON.stringify({ path: "guides", title: "Guides", md: "# Guides" }),
    "1.2/site.json": JSON.stringify(site("1.2", "1.2")),
  };

  afterEach(() => {
    delete (globalThis as Record<string, unknown>)[ASSETS_KEY];
    setDataReader(null);
  });

  it("reads versions, pages and missing files through a reader", async () => {
    const read: string[] = [];
    setDataReader(async (rel) => {
      read.push(rel);
      return files[rel] ?? null;
    });
    expect((await getSite()).label).toBe("1.4");
    expect((await getVersions()).map((v) => v.key)).toEqual(["latest", "1.2"]);
    expect((await getVersionSite("1.2"))?.version).toBe("1.2");
    expect(await getVersionSite("9.9")).toBeNull();
    expect((await getPage("guides"))?.md).toBe("# Guides");
    expect(await getPage("nope")).toBeNull();
    expect(await getSearch()).toBeNull();
    expect(read).toContain("latest/search.json");
  });

  it("reads through the Pages ASSETS binding below the base", async () => {
    const urls: string[] = [];
    (globalThis as Record<string, unknown>)[ASSETS_KEY] = {
      fetch: async (url: string) => {
        urls.push(url);
        const rel = new URL(url).pathname.replace(/^\/_data\//, "");
        return files[rel] ? new Response(files[rel]) : new Response("Not found", { status: 404 });
      },
    };
    setDataReader(null);
    expect((await getSite()).version).toBe("latest");
    expect((await getVersionSite("1.2"))?.label).toBe("1.2");
    expect(urls[0]).toBe("https://assets.invalid/_data/latest/site.json");
  });
});
