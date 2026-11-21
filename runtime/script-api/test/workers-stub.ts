// Stands in for "cloudflare:workers" under node.
export class WorkerEntrypoint<E> {
  ctx: { waitUntil(p: Promise<unknown>): void; props: unknown };
  env: E;
  constructor(ctx: { waitUntil(p: Promise<unknown>): void; props: unknown }, env: E) {
    this.ctx = ctx;
    this.env = env;
  }
}
