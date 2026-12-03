// Actions a page lends the command palette while it is mounted (the query builder's "add a filter", "run"): the
// palette lists them first under "This page". One page at a time; the latest mount wins.
import { useEffect, useRef, useSyncExternalStore } from "react";

export interface PageAction {
  id: string;
  label: string;
  hint?: string;
  run: () => void;
}

let current: PageAction[] = [];
const subs = new Set<() => void>();
const emit = () => {
  for (const s of subs) s();
};
const subscribe = (f: () => void) => {
  subs.add(f);
  return () => subs.delete(f);
};

/** Lends `actions` to the palette while the caller is mounted; handlers always run their latest closure. */
export function usePageActions(actions: PageAction[]) {
  const latest = useRef(actions);
  latest.current = actions;
  const key = actions.map((a) => `${a.id}\u0000${a.label}\u0000${a.hint ?? ""}`).join("\u0001");
  // biome-ignore lint/correctness/useExhaustiveDependencies: re-registered when the ids or labels change (`key`)
  useEffect(() => {
    const list = latest.current.map((a) => ({
      ...a,
      run: () => latest.current.find((x) => x.id === a.id)?.run(),
    }));
    current = list;
    emit();
    return () => {
      if (current === list) {
        current = [];
        emit();
      }
    };
  }, [key]);
}

/** The actions the mounted page lends (the palette's "This page" group). */
export const usePageActionList = (): PageAction[] =>
  useSyncExternalStore(
    subscribe,
    () => current,
    () => current,
  );
