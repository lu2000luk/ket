// A render adapter for the kit runtime in tests (the compiler generates the real one per family): a component is
// a function from props to a DOM node.
type C = (p: Record<string, unknown>) => Node;
export function mountComponent(c: C, el: Element, props: Record<string, unknown>) {
  el.replaceChildren(c(props));
  return {
    update: (p: Record<string, unknown>) => el.replaceChildren(c(p)),
    unmount: () => el.replaceChildren(),
  };
}

/** `h` of this family: a component call. */
export const h = (c: C, p: Record<string, unknown>) => c(p);

/** A DOM island the family does not manage (KitInput): mounted once per render in tests. */
export function Host(p: { mount: (el: Element, args: unknown) => unknown; args: unknown }) {
  const el = document.createElement("div");
  el.setAttribute("data-ket-kit-input", "");
  p.mount(el, p.args);
  return el;
}
