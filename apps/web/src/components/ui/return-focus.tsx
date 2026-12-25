// Where the focus goes when a dialog, sheet or palette closes: to what had it before. Base UI notes that element after
// the popup's first commit, when an `autoFocus` field inside already has the focus, so a dialog that a page opens
// itself (no trigger) gave the focus to a removed field, that is to the page body. Here it is noted while the popup
// renders, before that commit, and stays noted when the popup is opened again during its exit.
import { type RefObject, useRef, useState } from "react";

const MENU = '[role="menu"], [role="listbox"]';

/** the last focused element outside menus: what a menu goes away for, e.g. the row button whose item opens a dialog */
let last: Element | null = null;
if (typeof document !== "undefined")
  document.addEventListener("focusin", (e) => {
    if (e.target instanceof Element && !e.target.closest(MENU)) last = e.target;
  });

function Before({ into }: { into: RefObject<Element | null> }) {
  useState(() => {
    const now = document.activeElement;
    into.current = now?.closest(MENU) ? last : now;
  });
  return null;
}

/** `mark` goes inside the popup, `ref` and `finalFocus` on it (a caller's own `finalFocus` wins). */
export function useReturnFocus() {
  const before = useRef<Element | null>(null);
  const ref = useRef<HTMLDivElement>(null);
  const finalFocus = () => {
    const now = document.activeElement;
    // the focus went somewhere else meanwhile: leave it there
    if (now && now !== document.body && !ref.current?.contains(now)) return false;
    const el = before.current;
    return el instanceof HTMLElement && el.isConnected && el !== document.body ? el : null;
  };
  return { ref, finalFocus, mark: <Before into={before} /> };
}
