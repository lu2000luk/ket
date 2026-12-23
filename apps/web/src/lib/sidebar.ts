// Sidebar choices kept per member in localStorage (DESIGN.md "Sidebar"): which sections are collapsed
// (`ket:nav:sections:<member>`), the pinned pages of a project (`ket:nav:pins:<member>:<project>`), and the
// dismissed agent change lines (`ket:agent:dismissed:<member>`). Every access is wrapped: with storage blocked the choices live in
// memory for this page.
import { useCallback, useEffect, useMemo, useState, useSyncExternalStore } from "react";
import type { IconSpec } from "@/components/icons/entity-icon";

const memory = new Map<string, string>();
const listeners = new Set<() => void>();

function get(key: string): string | null {
  try {
    return localStorage.getItem(key);
  } catch {
    return memory.get(key) ?? null;
  }
}

function set(key: string, value: string) {
  try {
    localStorage.setItem(key, value);
  } catch {
    memory.set(key, value);
  }
  for (const l of listeners) l();
}

function subscribe(l: () => void) {
  listeners.add(l);
  window.addEventListener("storage", l);
  return () => {
    listeners.delete(l);
    window.removeEventListener("storage", l);
  };
}

function parse<T>(raw: string | null, valid: (v: unknown) => v is T, fallback: T): T {
  if (raw == null) return fallback;
  try {
    const v: unknown = JSON.parse(raw);
    return valid(v) ? v : fallback;
  } catch {
    return fallback;
  }
}

// --- collapsed sections -------------------------------------------------------------------------------------------

type OpenMap = Record<string, boolean>;
const NO_CHOICES: OpenMap = {};
const isOpenMap = (v: unknown): v is OpenMap =>
  typeof v === "object" && v !== null && !Array.isArray(v);

/**
 * Whether a sidebar section is open: the member's stored choice, else `fallback`. `reveal` (the section holds the
 * current page) drops a stored "collapsed" so the page's section opens.
 */
export function useSectionOpen(
  member: string,
  id: string,
  fallback: boolean,
): [open: boolean, setOpen: (open: boolean) => void, reveal: () => void] {
  const key = `ket:nav:sections:${member}`;
  const raw = useSyncExternalStore(
    subscribe,
    () => get(key),
    () => null,
  );
  const map = useMemo(() => parse(raw, isOpenMap, NO_CHOICES), [raw]);
  const update = useCallback(
    (open: boolean | undefined) => {
      const next = { ...parse(get(key), isOpenMap, NO_CHOICES) };
      if (open === undefined) delete next[id];
      else next[id] = open;
      set(key, JSON.stringify(next));
    },
    [key, id],
  );
  const stored = map[id];
  const reveal = useCallback(() => {
    if (stored === false) update(undefined);
  }, [stored, update]);
  return [typeof stored === "boolean" ? stored : fallback, update, reveal];
}

// --- pins ---------------------------------------------------------------------------------------------------------

/**
 * A pinned page: its path below the env (so pins follow an env switch), the label it had when pinned and the
 * entity's icon (owner item 3n), kept current while the page is open.
 */
export interface Pin {
  path: string;
  label: string;
  icon?: IconSpec | null;
}

const NO_PINS: Pin[] = [];
const isPins = (v: unknown): v is Pin[] =>
  Array.isArray(v) &&
  v.every(
    (p) =>
      typeof p === "object" &&
      p !== null &&
      typeof (p as Pin).path === "string" &&
      (p as Pin).path.startsWith("/") &&
      typeof (p as Pin).label === "string",
  );

export interface Pins {
  pins: Pin[];
  isPinned: (path: string) => boolean;
  /** pins `path` (once), or unpins it when already pinned */
  toggle: (pin: Pin) => void;
  /** changes a pinned page's stored fields (no-op when it is not pinned or nothing changes) */
  update: (path: string, patch: Partial<Omit<Pin, "path">>) => void;
}

export function usePins(member: string, project: string | undefined): Pins {
  const key = `ket:nav:pins:${member}:${project ?? ""}`;
  const raw = useSyncExternalStore(
    subscribe,
    () => get(key),
    () => null,
  );
  const pins = useMemo(() => parse(raw, isPins, NO_PINS), [raw]);
  const isPinned = useCallback((path: string) => pins.some((p) => p.path === path), [pins]);
  const toggle = useCallback(
    (pin: Pin) => {
      const now = parse(get(key), isPins, NO_PINS);
      const next = now.some((p) => p.path === pin.path)
        ? now.filter((p) => p.path !== pin.path)
        : [...now, pin];
      set(key, JSON.stringify(next));
    },
    [key],
  );
  const update = useCallback(
    (path: string, patch: Partial<Omit<Pin, "path">>) => {
      const now = parse(get(key), isPins, NO_PINS);
      const at = now.findIndex((p) => p.path === path);
      if (at < 0) return;
      const merged = { ...now[at], ...patch };
      if (merged.icon == null) delete merged.icon;
      if (JSON.stringify(merged) === JSON.stringify(now[at])) return;
      set(key, JSON.stringify(now.map((p, i) => (i === at ? merged : p))));
    },
    [key],
  );
  return { pins, isPinned, toggle, update };
}

// --- shared dashboards --------------------------------------------------------------------------------------------

/** `fresh`, or until it is loaded the list of the last visit, so the sections below it do not move (DESIGN.md). */
export function useRemembered<T>(name: string, fresh: T[] | undefined): T[] {
  const key = `ket:nav:last:${name}`;
  const [last] = useState(() => parse(get(key), Array.isArray as (v: unknown) => v is T[], []));
  useEffect(() => {
    if (fresh) set(key, JSON.stringify(fresh));
  }, [fresh, key]);
  return fresh ?? last;
}

// --- dismissed agent change lines ---------------------------------------------------------------------------------

// the newest ids kept; an older dismissed change is long hidden by later edits
const DISMISSED_MAX = 200;
const NO_IDS: string[] = [];
const isIds = (v: unknown): v is string[] =>
  Array.isArray(v) && v.every((x) => typeof x === "string");

/**
 * The agent change lines a member dismissed (`ket:agent:dismissed:<member>`, by the change's newest audit id, so a
 * later agent change to the same object shows again), and the ended moves of a repository (`gmg_` ids).
 */
export function useDismissed(
  member: string,
): [isDismissed: (id: string) => boolean, dismiss: (id: string) => void] {
  const key = `ket:agent:dismissed:${member}`;
  const raw = useSyncExternalStore(
    subscribe,
    () => get(key),
    () => null,
  );
  const ids = useMemo(() => parse(raw, isIds, NO_IDS), [raw]);
  const isDismissed = useCallback((id: string) => ids.includes(id), [ids]);
  const dismiss = useCallback(
    (id: string) => {
      const now = parse(get(key), isIds, NO_IDS).filter((x) => x !== id);
      set(key, JSON.stringify([...now, id].slice(-DISMISSED_MAX)));
    },
    [key],
  );
  return [isDismissed, dismiss];
}
