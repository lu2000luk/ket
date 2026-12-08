// Types of @ket/ui-kit/email (19 §10): Liquid helpers of React email templates.
// A `static` template receives one variables proxy per namespace root (`${user.props.firstName}` prints the Liquid
// output); a `per_message` template receives the recipient's real variables.
export type EmailVars = Record<string, any>;
export declare function v(path: string | object, fallback?: string): string;
export declare function V(props: { path: string | object; fallback?: string }): string;
export declare function If(props: { when: string; children?: unknown; else?: unknown }): unknown[];
export declare function Each(props: {
  of: string | object;
  as?: string;
  children?: unknown | ((item: any) => unknown);
}): unknown[];
export declare function __ketBegin(nonce: string): void;
export declare function __ketProps(roots: string[]): EmailVars;
