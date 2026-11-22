// expect-type style assertions for the *.test-d.ts files (compile-time only).
declare global {
  type Equal<A, B> =
    (<T>() => T extends A ? 1 : 2) extends <T>() => T extends B ? 1 : 2 ? true : false;
  function expectType<T extends true>(): void;
  function sink(...v: unknown[]): void;
}

export {};
