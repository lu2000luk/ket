// Shapes of the content pipeline's output (`.data/<version>/`), read by the server routes.

export interface NavItem {
  title: string;
  /** site path ("" = home) */
  path: string;
  /** a heading or "Label:" line that precedes this item's list in its README */
  section?: string;
  children?: NavItem[];
  /** children left out of this page's copy of the nav (a large group off the current branch) */
  more?: boolean;
}

export interface Tab {
  title: string;
  path: string;
  description: string;
}

export interface TocItem {
  id: string;
  title: string;
  depth: 2 | 3;
}

export interface PageMeta {
  path: string;
  /** the markdown file, relative to `docs/` */
  file: string;
  title: string;
  description: string;
  /** the tab's path, or null for pages outside every tab (home, contributing) */
  tab: string | null;
  generated: boolean;
  hidden: boolean;
}

export interface PageData extends PageMeta {
  html: string;
  toc: TocItem[];
  /** the markdown twin: the source with relative links made absolute */
  md: string;
}

export interface Site {
  version: string;
  base: string;
  tabs: Tab[];
  /** per tab path */
  nav: Record<string, NavItem[]>;
  /** per tab path: page paths in reading order (prev/next) */
  order: Record<string, string[]>;
  pages: Record<string, PageMeta>;
  /** old path → current path */
  aliases: Record<string, string>;
  /** the llms files of this version, site-relative (`llms.txt`, `guides/llms-full.txt`, …) */
  llms?: string[];
}
