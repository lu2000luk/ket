import type { NavItem } from "./types.ts";

/** Groups off the current branch with more pages than this ship without their children (a link to their page),
 * so a page's copy of the nav stays small next to the 1 000+ generated reference pages. */
export const INLINE_MAX = 60;

const count = (items: NavItem[] | undefined): number =>
  (items ?? []).reduce((n, i) => n + 1 + count(i.children), 0);
const holds = (i: NavItem, path: string): boolean =>
  i.path === path || (i.children ?? []).some((c) => holds(c, path));

/** The nav for the page at `current`: the branch holding it complete, top-level groups whole when small, deeper
 * groups off the branch as plain links (`more`). */
export function pruneNav(items: NavItem[], current: string, depth = 0): NavItem[] {
  return items.map((i) => {
    if (!i.children) return i;
    const keep = holds(i, current) || (depth === 0 && count(i.children) <= INLINE_MAX);
    if (keep) return { ...i, children: pruneNav(i.children, current, depth + 1) };
    const { children: _, ...rest } = i;
    return { ...rest, more: true };
  });
}
