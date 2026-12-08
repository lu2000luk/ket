// The UI Kit preview host page lives in public/ui-preview.{html,js}: a static page with its own CSP (data: module
// imports for the compiled item), loaded in a sandbox="allow-scripts" iframe so the item code runs in an opaque origin.
export const HOST_URL = "/ui-preview.html";

export interface A11yResult {
  /** Ket's own checks, `axe` (an axe-core 4.14.1 violation; its rule id in `value`) or `compile` */
  rule: "contrast" | "target" | "name" | "alt" | "dialog" | "motion" | "modal" | "compile" | "axe";
  severity: "error" | "warning";
  text: string;
  value?: string;
  min?: string;
}

/**
 * The checker and screenshot libraries the preview frame runs (19 §12, §13.4), as source text: the frame is an
 * opaque origin, so it cannot import modules from the dashboard; it evaluates what the parent posts, once per load.
 * Loaded only when a check or a snapshot is asked for.
 */
export async function frameLibs(): Promise<{ axe: string; shot: string }> {
  const [axe, shot] = await Promise.all([
    import("axe-core/axe.min.js?raw"),
    import("modern-screenshot/dist/index.mjs?raw"),
  ]);
  return { axe: axe.default, shot: shot.default };
}
