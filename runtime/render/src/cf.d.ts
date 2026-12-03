// The slice of "cloudflare:workers" the worker uses (workerd provides the module at runtime).
declare module "cloudflare:workers" {
  export class WorkerEntrypoint<E = unknown, P = unknown> {
    constructor(ctx: unknown, env: E);
    protected ctx: { waitUntil(p: Promise<unknown>): void; props: P };
    protected env: E;
  }
}
