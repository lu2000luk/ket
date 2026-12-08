// @ket/ui-kit/runtime (19 §3, §6.5, §7.3): the shared kit runtime chunk every compiled UI item imports. The UI
// compiler (Ket.UiKit.Compile) keeps `@ket/ui-kit` and `@ket/ui-kit/runtime` external and links them to this
// module's content-hashed chunk. This file is the module contract compiled items target: HTML snippets default-export
// htmlUi(html, behaviours), survey kits kit(inputs, custom), templates render <KitInput>. The mount, the binder, look
// tokens, strings, the focus trap and the action bridge are filled in by the SDK loader roadmap item (#375).
export const KIT_RUNTIME = 1;

/** An HTML snippet UI: the sanitized markup (asset URLs already content-hashed) and its behaviour modules. */
export function htmlUi(html, behaviours) {
  return { kind: "html", html, behaviours: behaviours || [] };
}

/** A survey kit: question type => lazy input module, custom types with their schemas. */
export function kit(inputs, custom) {
  return { kind: "kit", inputs: inputs || {}, custom: custom || {} };
}

/** Renders the kit input of `props.question` through the kit the template received. */
export function KitInput(props) {
  const k = props && props.kit;
  return k && typeof k.render === "function" ? k.render(props) : null;
}
