defmodule Ket.Test.UiVendor do
  @moduledoc """
  A fixture UI Kit vendor directory (19 §5) and a stand-in Tailwind CLI for compile tests (no network, no Node).

  `build!/1` writes small ESM stand-ins of the allow-list (preact with hooks, compat and jsx-runtime; react with an
  ESM entry wrapper under `ket-esm/` like the real CommonJS one; react-dom; motion; clsx; lucide-react) and their
  `lock.json`, so golden compiles are byte-stable for this fixed lock. `tailwind!/1` writes a POSIX `sh` script that
  answers like Tailwind v4 (a `:root` theme layer, `@property` registrations) plus the input's own rules.

      dir = Ket.Test.UiVendor.build!(tmp)      # then KET_UI_VENDOR_DIR = dir
  """
  use Boundary, check: [in: false, out: false]

  alias Ket.UiKit.Vendor

  @packages %{
    "node_modules/preact/package.json" =>
      ~s({"name":"preact","version":"11.2.0","type":"module","exports":{".":"./index.js","./hooks":"./hooks.js","./compat":"./compat.js","./jsx-runtime":"./jsx-runtime.js"}}),
    "node_modules/preact/index.js" => """
    export const Fragment = Symbol.for("ket.fragment");
    export function h(type, props, ...children) { return { type, props: { ...props, children } }; }
    export function render(vnode, el) { el.textContent = JSON.stringify(vnode); }
    """,
    "node_modules/preact/hooks.js" => """
    import { h } from "preact";
    export function useState(v) { return [v, () => h]; }
    export function useRef(v) { return { current: v }; }
    export function useLayoutEffect(f) { return f; }
    """,
    "node_modules/preact/compat.js" => """
    import { h } from "preact";
    export * from "preact";
    export * from "preact/hooks";
    export const createElement = h;
    export default { createElement: h };
    """,
    "node_modules/preact/jsx-runtime.js" => """
    import { h, Fragment } from "preact";
    export function jsx(type, props) { return h(type, props); }
    export { jsx as jsxs, Fragment };
    """,
    "node_modules/react/package.json" =>
      ~s({"name":"react","version":"19.3.1","type":"module","exports":{".":"./index.js","./jsx-runtime":"./jsx-runtime.js"}}),
    "node_modules/react/index.js" => """
    export function createElement(type, props) { return { type, props, react: true }; }
    export function useState(v) { return [v, () => {}]; }
    export function useRef(v) { return { current: v }; }
    export function useLayoutEffect(f) { return f; }
    export default { createElement };
    """,
    "node_modules/react/jsx-runtime.js" => """
    import { createElement } from "react";
    export const jsx = createElement;
    export const jsxs = createElement;
    export const Fragment = "react.fragment";
    """,
    "node_modules/react-dom/package.json" =>
      ~s({"name":"react-dom","version":"19.3.1","type":"module","exports":{".":"./index.js","./client":"./client.js"}}),
    "node_modules/react-dom/index.js" => """
    export function createPortal(children) { return children; }
    export default { createPortal };
    """,
    "node_modules/react-dom/client.js" =>
      "export function createRoot() { return { render() {} }; }\n",
    "node_modules/motion/package.json" =>
      ~s({"name":"motion","version":"14.14.0","type":"module","exports":{".":"./index.js","./mini":"./mini.js","./react":"./react.js"}}),
    "node_modules/motion/index.js" =>
      "export function animate(el, k) { return { el, k, full: true }; }\n",
    "node_modules/motion/mini.js" => "export function animate(el, k) { return { el, k }; }\n",
    "node_modules/motion/react.js" => """
    import { createElement } from "react";
    export const motion = { div: (p) => createElement("div", p) };
    """,
    "node_modules/clsx/package.json" =>
      ~s({"name":"clsx","version":"2.1.1","type":"module","exports":{".":"./index.js"}}),
    "node_modules/clsx/index.js" => """
    export function clsx(...a) { return a.filter(Boolean).join(" "); }
    export default clsx;
    """,
    "node_modules/lucide-react/package.json" =>
      ~s({"name":"lucide-react","version":"1.77.0","type":"module","exports":{".":"./index.js"}}),
    "node_modules/lucide-react/index.js" => """
    import { createElement } from "react";
    export const Check = (p) => createElement("svg", p);
    export const X = (p) => createElement("svg", { ...p, x: 1 });
    """,
    # a transitive dependency in the npm ci tree, not on the allow-list
    "node_modules/scheduler/package.json" =>
      ~s({"name":"scheduler","version":"0.27.0","type":"module","exports":{".":"./index.js"}}),
    "node_modules/scheduler/index.js" => "export const unstable_now = () => 0;
",
    # the real vendor build writes one such wrapper per CommonJS runtime specifier
    "ket-esm/react.js" => """
    export { createElement, useState } from "react";
    export { default } from "react";
    """
  }

  # `build!(root, email: true)`: stand-ins of react-email and @react-email/render (a tiny tree-to-HTML renderer over
  # the fixture React's elements, and a plain-text pass) for React email tests (19 §10)
  @email_packages %{
    "node_modules/react-email/package.json" =>
      ~s({"name":"react-email","version":"6.11.14","type":"module","exports":{".":"./index.js"}}),
    "node_modules/react-email/index.js" => """
    import { createElement } from "react";
    const tag = (t) => (p) => createElement(t, p);
    export const Html = (p) => createElement("html", { lang: p.lang || "en", children: p.children });
    export const Head = tag("head");
    export const Body = tag("body");
    export const Container = tag("div");
    export const Heading = tag("h1");
    export const Text = tag("p");
    export const Link = tag("a");
    export const Button = (p) => createElement("a", { href: p.href, class: "button", children: p.children });
    """,
    "node_modules/@react-email/render/package.json" =>
      ~s({"name":"@react-email/render","version":"2.3.1","type":"module","exports":{".":"./index.js"}}),
    "node_modules/@react-email/render/index.js" => ~S"""
    const esc = (s) => String(s).replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;")
      .replace(/"/g, "&quot;").replace(/'/g, "&#x27;");
    function html(n) {
      if (n == null || typeof n === "boolean") return "";
      if (Array.isArray(n)) return n.map(html).join("");
      if (typeof n !== "object") return esc(n);
      if (typeof n.type === "function") return html(n.type(n.props || {}));
      const p = n.props || {};
      if (n.type === "react.fragment") return html(p.children);
      let a = "";
      for (const k of Object.keys(p)) if (k !== "children" && p[k] != null) a += ` ${k}="${esc(p[k])}"`;
      return `<${n.type}${a}>${html(p.children)}</${n.type}>`;
    }
    const text = (h) => h.replace(/<a [^>]*href="([^"]*)"[^>]*>(.*?)<\/a>/g, "$2 $1")
      .replace(/<\/(p|h1|div)>/g, "\n").replace(/<[^>]+>/g, "")
      .replace(/&quot;/g, '"').replace(/&#x27;/g, "'").replace(/&lt;/g, "<").replace(/&gt;/g, ">")
      .replace(/&amp;/g, "&").trim();
    export async function render(el, opts) {
      const h = "<!DOCTYPE html>" + html(el);
      return opts && opts.plainText ? text(h) : h;
    }
    """
  }

  @entries %{
    "preact" => %{"default" => false},
    "preact/hooks" => %{"default" => false},
    "preact/compat" => %{"default" => true},
    "preact/jsx-runtime" => %{"default" => false},
    "react" => %{"file" => "ket-esm/react.js", "default" => true},
    "react-dom" => %{"default" => true},
    "react-dom/client" => %{"default" => false},
    "react/jsx-runtime" => %{"default" => false},
    "motion" => %{"default" => false},
    "motion/mini" => %{"default" => false},
    "motion/react" => %{"default" => false}
  }

  @doc "Writes the fixture vendor directory under `root` and returns it (`email: true` adds the email stand-ins)."
  def build!(root, opts \\ []) do
    dir = Path.join(root, "ui-vendor")
    packages = if opts[:email], do: Map.merge(@packages, @email_packages), else: @packages

    for {rel, text} <- packages do
      path = Path.join(dir, rel)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, text)
    end

    files =
      Map.new(packages, fn {rel, text} ->
        {rel, Base.encode16(:crypto.hash(:sha256, text), case: :lower)}
      end)

    packages =
      Map.new(Vendor.pins(), fn {n, v, l} -> {n, %{"version" => v, "license" => l}} end)

    lock = %{"version" => 1, "packages" => packages, "entries" => @entries, "files" => files}
    File.write!(Path.join(dir, "lock.json"), Jason.encode!(lock))
    dir
  end

  @tailwind """
  #!/bin/sh
  # stand-in for the Tailwind v4 CLI: -i <input> -o <output> [--minify] [--cwd <dir>]
  while [ $# -gt 0 ]; do
    case "$1" in
      -i) in="$2"; shift 2 ;;
      -o) out="$2"; shift 2 ;;
      *) shift ;;
    esac
  done
  {
    printf '%s' '/*! tailwindcss v4.3.5 | MIT License | https://tailwindcss.com */@layer properties;@layer theme,base,components,utilities;@layer theme{:root,:host{--color-red-500:oklch(63.7% .237 25.331)}}@layer utilities{.shadow{--tw-shadow:0 1px 3px 0 var(--tw-shadow-color,#0000001a);box-shadow:var(--tw-shadow)}'
    grep -q -- '--color-ket-surface' "$in" && printf '%s' '.bg-ket-surface{background-color:var(--ket-surface)}'
    printf '%s' '}'
    sed -n '/@theme inline/q;/@import/d;p' "$in" | tr -d '\\n'
    printf '%s' '@property --tw-shadow{syntax:"*";inherits:false;initial-value:0 0 #0000}@property --tw-shadow-color{syntax:"*";inherits:false}'
  } > "$out"
  """

  @doc "Writes the stand-in Tailwind CLI under `root` (mode 755) and returns its path."
  def tailwind!(root) do
    path = Path.join(root, "tailwindcss")
    File.mkdir_p!(root)
    File.write!(path, @tailwind)
    File.chmod!(path, 0o755)
    path
  end

  @doc "A gzipped npm tarball (`package/…`) of `files` (`%{relative path => text}`)."
  def tarball(files) do
    path = Path.join(System.tmp_dir!(), "ket-tgz-#{System.unique_integer([:positive])}.tgz")

    :ok =
      :erl_tar.create(
        String.to_charlist(path),
        for({rel, text} <- files, do: {String.to_charlist("package/" <> rel), text}),
        [:compressed]
      )

    bin = File.read!(path)
    File.rm!(path)
    bin
  end
end
