export {};

declare global {
  namespace Ket {
    type HookSlot<C, R = void> = ((ctx: C) => R) | undefined;
    interface HookPoint<C> {
      background: HookSlot<C>;
    }
    interface CrashContext {
      readonly id: string;
    }
    interface CrashApi {
      get report(): HookPoint<CrashContext>;
      set report(h: HookSlot<CrashContext>);
      get issueCreated(): HookPoint<CrashContext>;
      set issueCreated(h: HookSlot<CrashContext>);
    }
  }
  const crash: Ket.CrashApi;
}
