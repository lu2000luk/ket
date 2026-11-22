// Sudo mode (08 §2.8): a `403 reauth_required` answer parks the call here until the re-auth dialog settles it.
type Listener = (pending: boolean) => void;
let waiting: ((ok: boolean) => void)[] = [];
const listeners = new Set<Listener>();

export function requestReauth(): Promise<boolean> {
  return new Promise((resolve) => {
    waiting.push(resolve);
    for (const l of listeners) l(true);
  });
}

export function settleReauth(ok: boolean) {
  const w = waiting;
  waiting = [];
  for (const r of w) r(ok);
  for (const l of listeners) l(false);
}

export function onReauth(l: Listener) {
  listeners.add(l);
  return () => {
    listeners.delete(l);
  };
}
