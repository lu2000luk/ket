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
