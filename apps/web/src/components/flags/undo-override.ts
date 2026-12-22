import { toast } from "@/lib/toast";

/** "Override removed" with Undo, which sets it again with the time it had left. */
export function undoOverride(
  o: { variant: string | null; expires_at: number | null },
  done: string,
  restore: (v: { variant: string; ttl_ms?: number }) => void,
) {
  const { variant, expires_at } = o;
  if (!variant) return void toast.success(done);
  toast.undo(done, () =>
    restore({
      variant,
      ...(expires_at ? { ttl_ms: Math.max(1000, expires_at - Date.now()) } : {}),
    }),
  );
}
