import type { KetPlugin } from "./types.ts";

/**
 * The autocapture plugin point (roadmap #39 stage 2). `init` calls this once when any
 * `autocapture` switch is on and installs the plugin it resolves with through `ket.use`.
 *
 * Stage 2 replaces the body with a lazy chunk, e.g.
 *   `return (await import("./autocapture/index.ts")).autocapture;`
 * where `autocapture` is a `KetPlugin`: it reads `api.autocapture` (the resolved switches), records
 * through `api.capture("$pageview" | "$autocapture" | …)`, flushes pending state in `api.onHide`
 * (which runs before the queue is flushed on page hide), and returns its teardown function.
 */
export const loadAutocapture = async (): Promise<KetPlugin | undefined> => undefined;
