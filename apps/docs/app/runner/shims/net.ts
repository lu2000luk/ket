// `node:net` and `node:dns/promises` for the browser runner: the bridge emulator's egress guard only runs for
// unmocked fetches, which the runner answers itself (nothing leaves the browser).
export const isIP = (s: string): number =>
  /^\d{1,3}(\.\d{1,3}){3}$/.test(s) ? 4 : s.includes(":") ? 6 : 0;
export const lookup = async (): Promise<{ address: string }[]> => [];
