import { useEffect, useState } from "react";

/** `value` once it has stopped changing for `ms` (compared by JSON, so a rebuilt object with equal content is no change). */
export function useDebounced<T>(value: T, ms = 300): T {
  const [out, setOut] = useState(value);
  const key = JSON.stringify(value);
  // biome-ignore lint/correctness/useExhaustiveDependencies: keyed by content, `value` changes with `key`
  useEffect(() => {
    const h = setTimeout(() => setOut(value), ms);
    return () => clearTimeout(h);
  }, [key, ms]);
  return out;
}
