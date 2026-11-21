import type { KetPlugin } from "./types.ts";

/**
 * The autocapture plugin point. `init` calls this once when any `autocapture` switch is on and
 * installs the plugin it resolves with through `ket.use`. The plugin lives in a lazy chunk so the
 * core stays inside its size budget (02 §14.4).
 */
export const loadAutocapture = async (): Promise<KetPlugin | undefined> =>
  (await import("./autocapture/index.ts")).autocapture;
