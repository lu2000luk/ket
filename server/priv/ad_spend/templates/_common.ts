// ───────── helpers (the same in every Ket ad spend template) ─────────
// eslint-disable-next-line @typescript-eslint/no-explicit-any
type Json = any;
type Row = Ket.AdSpendRow;
type FetchInit = Parameters<typeof utils.fetch>[1];
interface State {
  lastDay?: string;
  refreshToken?: string;
  [k: string]: Ket.JsonValue | undefined;
}

const DAY_MS = 86_400_000;
const isoDay = (t: number): string => new Date(t).toISOString().slice(0, 10);
const addDays = (day: string, n: number): string =>
  isoDay(Date.parse(`${day}T00:00:00Z`) + n * DAY_MS);
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
const num = (v: unknown): number => {
  const n = Number(v);
  return Number.isFinite(n) ? n : 0;
};
const fromMicros = (v: unknown): number => num(v) / 1_000_000;
const ids = (s: string): string[] => s.split(/[\s,]+/).filter(Boolean);
const query = (o: Record<string, string | number | undefined>): string =>
  new URLSearchParams(
    Object.entries(o)
      .filter(([, v]) => v !== undefined)
      .map(([k, v]) => [k, String(v)]),
  ).toString();

let backoffMs = 1000;

/** A config var of this environment (dashboard config), else `fallback`. */
function setting(ctx: Ket.ScheduleContext, key: string, fallback: string): string {
  const v = (ctx.config as Record<string, unknown>)[key];
  if (typeof v === "number") return String(v);
  return typeof v === "string" && v !== "" ? v : fallback;
}

/** [last synced day − restatement days, today] (UTC days); the first run reads AD_SPEND_FIRST_RUN_DAYS days. */
function syncWindow(ctx: Ket.ScheduleContext, state: State): { from: string; to: string } {
  const to = isoDay(Date.now());
  const restate = num(setting(ctx, "AD_SPEND_RESTATEMENT_DAYS", "7"));
  const first = Math.max(1, num(setting(ctx, "AD_SPEND_FIRST_RUN_DAYS", "30")));
  const from = state.lastDay ? addDays(state.lastDay, -restate) : addDays(to, -(first - 1));
  return { from: from > to ? to : from, to };
}

/** [from, to] in windows of at most `days` days. */
function windows(from: string, to: string, days: number): Array<[string, string]> {
  const out: Array<[string, string]> = [];
  for (let a = from; a <= to; a = addDays(a, days)) {
    const b = addDays(a, days - 1);
    out.push([a, b < to ? b : to]);
  }
  return out;
}

/** utils.fetch with retries: 429 and 5xx back off exponentially (or as Retry-After says), at most 5 tries. */
async function request(url: string, init: FetchInit = {}): Promise<Response> {
  for (let attempt = 0; ; attempt++) {
    const res = await utils.fetch(url, init);
    if ((res.status === 429 || res.status >= 500) && attempt < 4) {
      const after = Number(res.headers.get("retry-after"));
      await sleep(after > 0 ? Math.min(after * 1000, 60_000) : backoffMs * 2 ** attempt);
      continue;
    }
    if (!res.ok) {
      const text = (await res.text()).slice(0, 300);
      throw new Error(
        `${init?.method ?? "GET"} ${new URL(url).pathname}: HTTP ${res.status} ${text}`,
      );
    }
    return res;
  }
}

const getJson = async (url: string, init?: FetchInit): Promise<Json> =>
  (await request(url, init)).json();

/** The source's state (cursors, a rotated refresh token). */
async function loadState(): Promise<State> {
  return ((await utils.adSpend.state(SOURCE)) as State | null) ?? {};
}

const saveState = (state: State) => utils.adSpend.setState(SOURCE, state as Ket.JsonValue);

/**
 * OAuth 2.0 refresh: the newest refresh token (a rotated one kept in the state, else the secret) for an access
 * token. A rotated refresh token is saved at once, since the old one stops working. After replacing the secret,
 * clear the state (ad_spend_sources.set_state with null) so the new one is used.
 */
async function refreshAccess(
  state: State,
  url: string,
  secretName: string,
  form: Record<string, string>,
  headers: Record<string, string> = {},
): Promise<string> {
  const refresh = state.refreshToken ?? (await secrets.get(secretName));
  const t = await getJson(url, {
    method: "POST",
    headers: { "content-type": "application/x-www-form-urlencoded", ...headers },
    body: query({ grant_type: "refresh_token", refresh_token: refresh, ...form }),
  });
  if (typeof t.refresh_token === "string" && t.refresh_token !== refresh) {
    state.refreshToken = t.refresh_token;
    await saveState(state);
  }
  if (typeof t.access_token !== "string") throw new Error("the token response has no access_token");
  return t.access_token;
}

const basic = (user: string, pass: string) => `Basic ${btoa(`${user}:${pass}`)}`;

/**
 * Writes the rows, replacing the source's rows of the days they cover (restated spend and campaigns no longer
 * reported go): ≤ 10 000 rows per call, a day never split across calls.
 */
async function write(ctx: Ket.ScheduleContext, rows: Row[]): Promise<number> {
  const byDay = new Map<string, Row[]>();
  for (const r of rows) byDay.set(r.date, [...(byDay.get(r.date) ?? []), r]);
  let batch: Row[] = [];
  let written = 0;
  const flush = async () => {
    if (!batch.length) return;
    const r = await utils.adSpend.upsert(SOURCE, batch, { replaceDates: true });
    written += r.written;
    if (r.rejected.length)
      ctx.log.warn(`${r.rejected.length} rows rejected`, { first: r.rejected[0] });
    batch = [];
  };
  for (const day of [...byDay.keys()].sort()) {
    const group = byDay.get(day) as Row[];
    if (batch.length + group.length > 10_000) await flush();
    batch.push(...group);
  }
  await flush();
  return written;
}

/** The whole run: state, window, fetch, write, then the new last day. */
async function sync(
  ctx: Ket.ScheduleContext,
  fetchRows: (state: State, from: string, to: string) => Promise<Row[]>,
): Promise<{ from: string; to: string; rows: number }> {
  backoffMs = num(setting(ctx, "AD_SPEND_BACKOFF_MS", "1000"));
  const state = await loadState();
  const { from, to } = syncWindow(ctx, state);
  const rows = (await fetchRows(state, from, to)).filter((r) => r.date >= from && r.date <= to);
  const n = await write(ctx, rows);
  state.lastDay = to;
  await saveState(state);
  ctx.log.info(`synced ${n} rows`, { from, to });
  return { from, to, rows: n };
}
