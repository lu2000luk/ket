// The fixture's render adapter for the kit runtime: a component is a function from props to a DOM node (the UI
// compiler generates the Preact or React one).
export function mountComponent(c, el, props) {
  el.replaceChildren(c(props));
  return { update: (p) => el.replaceChildren(c(p)), unmount: () => el.replaceChildren() };
}
