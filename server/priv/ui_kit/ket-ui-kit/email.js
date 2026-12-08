// @ket/ui-kit/email (19 §10): helpers of React email templates (`templates/<key>/email.tsx`). They emit Liquid as
// tokens `[[ket<nonce>:<hex>]]` that the server turns back into Liquid after the render (Ket.Messaging.Templates.
// ReactEmail), so React's escaping never touches the Liquid and a `static` template becomes an ordinary Liquid
// template. The nonce is per render, so end-user text that looks like a token is never read as one. Hex survives
// the plain-text conversion upper-casing headings.
let nonce = "";

/** @internal Set by the compiled email module before each render (renders run one at a time per isolate). */
export function __ketBegin(n) {
  nonce = String(n || "");
}

const hex = (s) =>
  Array.from(new TextEncoder().encode(s), (b) => b.toString(16).padStart(2, "0")).join("");
const tok = (liquid) => `[[ket${nonce}:${hex(liquid)}]]`;
const PATH = Symbol.for("ket.email.path");

/** A Liquid string literal (Liquid has no escapes: the quote the text lacks, else curly double quotes). */
function lit(s) {
  const t = String(s);
  if (!t.includes('"')) return `"${t}"`;
  if (!t.includes("'")) return `'${t}'`;
  return `"${t.replace(/"/g, "”")}"`;
}

const pathOf = (p) => (p && typeof p === "object" && p[PATH]) || String(p);

/** A variables proxy: `${user.props.firstName}` prints `{{ user.props.firstName }}`. */
function proxy(path) {
  return new Proxy(
    {},
    {
      get(_t, k) {
        if (k === PATH) return path;
        if (k === Symbol.toPrimitive || k === "toString" || k === "valueOf" || k === "toJSON")
          return () => tok(`{{ ${path} }}`);
        if (typeof k === "symbol" || k === "then" || k === "$$typeof") return undefined;
        return proxy(/^[A-Za-z_][\w-]*$/.test(k) ? `${path}.${k}` : `${path}[${lit(k)}]`);
      },
    },
  );
}

/** @internal The props of a `static` render: one proxy per namespace root. */
export function __ketProps(roots) {
  const props = {};
  for (const r of roots || []) props[r] = proxy(r);
  return props;
}

/** `{{ path | default: fallback }}` as an href or text: `href={v("ket.preferences_url")}`. */
export function v(path, fallback) {
  const p = pathOf(path);
  return tok(fallback === undefined ? `{{ ${p} }}` : `{{ ${p} | default: ${lit(fallback)} }}`);
}

/** Prints a variable: `<V path="user.props.firstName" fallback="there" />`. */
export function V({ path, fallback }) {
  return v(path, fallback);
}

/** `{% if when %}children{% else %}else{% endif %}`; `when` is a Liquid condition. */
export function If({ when, children, else: otherwise }) {
  const out = [tok(`{% if ${when} %}`), children];
  if (otherwise != null) out.push(tok("{% else %}"), otherwise);
  out.push(tok("{% endif %}"));
  return out;
}

/** `{% for as in of %}children{% endfor %}`; a function child gets the loop variable's proxy. */
export function Each({ of, as = "item", children }) {
  const body = typeof children === "function" ? children(proxy(as)) : children;
  return [tok(`{% for ${as} in ${pathOf(of)} %}`), body, tok("{% endfor %}")];
}
