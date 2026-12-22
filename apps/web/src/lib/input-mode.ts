/** Keeps `data-input` on the document as "key" or "pointer", whichever acted last: what a key opens does not animate. */
export function watchInputMode(): () => void {
  const root = document.documentElement;
  const key = () => root.setAttribute("data-input", "key");
  const pointer = () => root.setAttribute("data-input", "pointer");
  // capture: a handler that stops the event is what often opens the surface
  document.addEventListener("keydown", key, true);
  document.addEventListener("pointerdown", pointer, true);
  return () => {
    document.removeEventListener("keydown", key, true);
    document.removeEventListener("pointerdown", pointer, true);
  };
}
