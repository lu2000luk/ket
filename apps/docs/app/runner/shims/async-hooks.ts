// `node:async_hooks` for the browser runner (30 §8.6): the runner worker runs one invocation at a time, so the
// store `run` sets stays the current one (also in the callbacks and timers that follow) until the next `run`.
export class AsyncLocalStorage<T> {
  private store: T | undefined;

  run<R>(store: T, f: () => R): R {
    this.store = store;
    return f();
  }

  getStore(): T | undefined {
    return this.store;
  }
}
