// The kit runtime (server/priv/ui_kit/ket-ui-kit/runtime.js, aliased in vitest.config.ts) as the tests use it.
declare module "@ket/ui-kit/runtime" {
  type P = Record<string, unknown>;
  export function htmlUi(html: string, behaviours?: unknown[]): unknown;
  export function test(expr: string, scope: unknown): boolean;
  export function get(scope: unknown, path: string): unknown;
  export function lookCss(look: unknown, selector: string): string;
  export function bindHtml(root: Element, html: string, props: P): (props: P) => void;
  export function kit(inputs: P, custom?: P, mount?: unknown): P & { fallback?: unknown };
  export function KitInput(props: P): Node;
  export function mountUi(
    ui: unknown,
    o: P,
  ): { root: HTMLElement; update(p: P): void; unmount(): Promise<void> };
}
