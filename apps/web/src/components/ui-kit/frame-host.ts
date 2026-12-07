// The UI Kit preview host page lives in public/ui-preview.{html,js}: a static page with its own CSP (data: module
// imports for the compiled item), loaded in a sandbox="allow-scripts" iframe so the item code runs in an opaque origin.
export const HOST_URL = "/ui-preview.html";

export interface A11yResult {
  rule: "contrast" | "target" | "name" | "alt" | "dialog" | "motion" | "modal" | "compile";
  severity: "error" | "warning";
  text: string;
  value?: string;
  min?: string;
}
