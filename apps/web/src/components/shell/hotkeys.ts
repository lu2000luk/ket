// Global keyboard shortcuts (08 §1 "keyboard shortcuts + shortcut sheet"), bound from the action registry
// (`lib/actions.ts`): Mod+K palette, `?` sheet, `[` sidebar, `g` + key go. `run` returns whether it handled the id.
import { useEffect, useRef } from "react";
import { actionForKey } from "@/lib/actions";

export { isMac } from "@/lib/actions";

const typing = (el: EventTarget | null) =>
  el instanceof HTMLElement &&
  (el.isContentEditable || ["INPUT", "TEXTAREA", "SELECT"].includes(el.tagName));

export function useHotkeys(run: (id: string) => boolean) {
  const ref = useRef(run);
  ref.current = run;
  useEffect(() => {
    let chord = 0;
    const onKey = (e: KeyboardEvent) => {
      const mod = e.metaKey || e.ctrlKey;
      // Mod combos work while typing too (the palette opens from any field)
      if (!mod && (e.altKey || e.defaultPrevented || typing(e.target))) return;
      const fresh = chord > 0 && Date.now() - chord < 1500;
      chord = 0;
      const action = actionForKey(e, fresh && !mod);
      if (action) {
        if (ref.current(action.id)) e.preventDefault();
      } else if (!mod && !fresh && e.key === "g") chord = Date.now();
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, []);
}
