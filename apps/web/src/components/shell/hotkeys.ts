// Global keyboard shortcuts (08 §1 "keyboard shortcuts + shortcut sheet"): Mod+K palette, `?` sheet, `g` + key go,
// `[` collapses or expands the sidebar.
import { useEffect, useRef } from "react";

export interface Hotkeys {
  palette: () => void;
  sheet: () => void;
  go: (key: string) => boolean;
  sidebar?: () => void;
}

const typing = (el: EventTarget | null) =>
  el instanceof HTMLElement &&
  (el.isContentEditable || ["INPUT", "TEXTAREA", "SELECT"].includes(el.tagName));

export function useHotkeys(h: Hotkeys) {
  const ref = useRef(h);
  ref.current = h;
  useEffect(() => {
    let chord = 0;
    const onKey = (e: KeyboardEvent) => {
      if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === "k") {
        e.preventDefault();
        ref.current.palette();
        return;
      }
      if (e.metaKey || e.ctrlKey || e.altKey || e.defaultPrevented || typing(e.target)) return;
      if (e.key === "?") {
        e.preventDefault();
        ref.current.sheet();
      } else if (e.key === "[" && ref.current.sidebar) {
        e.preventDefault();
        ref.current.sidebar();
      } else if (chord && Date.now() - chord < 1500) {
        chord = 0;
        if (ref.current.go(e.key.toLowerCase())) e.preventDefault();
      } else if (e.key === "g") {
        chord = Date.now();
      }
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, []);
}

export const isMac = () =>
  typeof navigator !== "undefined" && /Mac|iPhone|iPad/.test(navigator.platform);
