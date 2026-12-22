// The large reference pages (a toolset's 150 tools, every hook): the document carries the first sections whole and
// only the heading and lead of the others; boot.js puts their bodies in from one JSON file right after load. Client
// navigations, the twins, search and the MCP read the full page.
import { createHash } from "node:crypto";
import { sitePath } from "../base.ts";
import { twinPath } from "./links.ts";

/** Marks a section's body as one that may load after the document (content/reference.ts). */
export const later = (body: string) => `<!--later-->${body}<!--/later-->`;

const BODY = /<!--later-->([\s\S]*?)<!--\/later-->/g;
/** Bytes of a document's article: with the shell and the sidebar a page stays below check:size's 150 KB. */
export const DOCUMENT_MAX = 80 * 1024;

export interface Split {
  /** the whole page */
  html: string;
  /** what a document carries, when it is not the whole page */
  short?: string;
  /** the bodies left out, in order, and their file below the version's base */
  sections?: { file: string; bodies: string[] };
}

/** Splits a page of the version at `base`; whole when it fits or has no marked bodies. */
export function splitSections(marked: string, base: string, path: string): Split {
  const html = marked.replace(BODY, "$1");
  if (Buffer.byteLength(html) <= DOCUMENT_MAX || html === marked) return { html };
  let size = Buffer.byteLength(marked.replace(BODY, ""));
  const bodies: string[] = [];
  for (const [, body] of marked.matchAll(BODY)) {
    size += Buffer.byteLength(body);
    // from the first body that does not fit on, all are left out: what is above them never moves
    if (bodies.length || size > DOCUMENT_MAX) bodies.push(body);
  }
  if (!bodies.length) return { html };
  // the name changes with the content: a cached file never meets another build's document
  const hash = createHash("sha256").update(JSON.stringify(bodies)).digest("hex").slice(0, 8);
  const file = `_sections/${path}.${hash}.json`;
  let left = [...marked.matchAll(BODY)].length - bodies.length;
  let first = true;
  const short = marked.replace(BODY, (_, body: string) => {
    if (left-- > 0) return body;
    if (!first) return "<div data-later></div>";
    first = false;
    // the link is for readers without JavaScript, or without the file
    return `<div data-later data-src="${sitePath(base, file)}"><a data-feature="markdown" href="${twinPath(base, path)}">View as markdown</a></div>`;
  });
  return { html, short, sections: { file, bodies } };
}
