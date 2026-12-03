// The render worker's entry (15 §6.3): Ket.Exports.Render serves this bundle under a `ket-render:<sha>` key and
// invokes it on the sandbox pool with no bridge context, so it has no capabilities (every bridge call and fetch is
// refused). The host calls `invoke(call)`; `call.input` is a RenderInput.
import { WorkerEntrypoint } from "cloudflare:workers";
import { type RenderInput, render } from "./render.ts";

export default class RenderEntrypoint extends WorkerEntrypoint {
  ping(): string {
    return "pong";
  }

  manifest() {
    return { apiVersion: "render", hooks: [], capabilities: {}, schedules: [] };
  }

  invoke(call: { input?: RenderInput }) {
    try {
      return { result: render(call.input as RenderInput), logs: [], effects: [] };
    } catch (e) {
      const err = e as Error;
      return {
        result: null,
        error: { name: err.name, message: err.message },
        logs: [],
        effects: [],
      };
    }
  }
}
