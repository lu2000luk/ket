// The Tail Worker of Ket: Cloudflare calls `tail` after each run of a Worker that names this one in `tail_consumers`,
// and it posts the outcome, logs and exceptions as OTLP/JSON logs. No dependencies and no build beyond the types.
// https://developers.cloudflare.com/workers/runtime-apis/handlers/tail/

export interface Env {
  /** Ket's OTLP logs endpoint, e.g. https://ket.example.com/otlp/v1/logs */
  KET_URL: string;
  /** The key of the Ket destination (a secret) */
  KET_KEY: string;
}

export interface TailItem {
  scriptName?: string | null;
  scriptVersion?: { id?: string } | null;
  dispatchNamespace?: string | null;
  entrypoint?: string | null;
  outcome: string;
  eventTimestamp?: number | null;
  cpuTime?: number;
  wallTime?: number;
  event?: {
    request?: { method: string; url: string; headers: Record<string, string> };
    response?: { status: number };
    cron?: string;
    scheduledTime?: number;
    queue?: string;
    batchSize?: number;
  } | null;
  logs: { timestamp: number; level: string; message: unknown }[];
  exceptions: { timestamp: number; name: string; message: string; stack?: string }[];
}

type Value = string | number | null | undefined;

const SEVERITY: Record<string, number> = {
  trace: 1,
  debug: 5,
  log: 9,
  info: 9,
  warn: 13,
  error: 17,
};
const FAILED = ["exception", "exceededCpu", "exceededMemory"];
const ATTEMPTS = 2;

function attributes(pairs: Record<string, Value>) {
  return Object.entries(pairs)
    .filter(([, v]) => v !== undefined && v !== null && v !== "")
    .map(([key, v]) => ({
      key,
      value:
        typeof v === "number"
          ? Number.isInteger(v)
            ? { intValue: String(v) }
            : { doubleValue: v }
          : { stringValue: v },
    }));
}

// console.log("a", { b: 1 }): the arguments with spaces between, as a terminal shows them
function text(message: unknown): string {
  if (typeof message === "string") return message;
  if (Array.isArray(message)) return message.map(text).join(" ");
  return message === undefined ? "undefined" : JSON.stringify(message);
}

function kind(event: TailItem["event"]): string {
  if (event?.request) return "fetch";
  if (event?.cron !== undefined) return "scheduled";
  return event?.queue ? "queue" : "";
}

function resourceLogs(item: TailItem) {
  const { event } = item;
  const { request } = event ?? {};
  const script = item.scriptName || "cloudflare-worker";
  const [, traceId, spanId] =
    /^[0-9a-f]{2}-([0-9a-f]{32})-([0-9a-f]{16})-/.exec(request?.headers?.traceparent ?? "") ?? [];
  const at = item.eventTimestamp ?? Date.now();
  // `<id>-<data center>`: Cloudflare's own logs and spans have the id alone
  const ray = request?.headers?.["cf-ray"]?.split("-")[0];

  // on each record, where the OTLP export and Logpush rows have them too
  const shared: Record<string, Value> = {
    "cloudflare.script_name": script,
    "cloudflare.script_version.id": item.scriptVersion?.id,
    "cloudflare.dispatch_namespace": item.dispatchNamespace,
    "cloudflare.entrypoint": item.entrypoint,
    "cloudflare.event_type": kind(event),
    "cloudflare.outcome": item.outcome,
    "cloudflare.ray_id": ray,
    "http.request.method": request?.method,
    // a query can hold tokens
    "url.full": request?.url.split(/[?#]/)[0],
    // what names the run on every path when it has no ray id
    "cloudflare.event_time": ray ? undefined : item.eventTimestamp,
    "cloudflare.scheduled_time": event?.scheduledTime,
    "faas.cron": event?.cron,
  };

  const record = (
    ms: number,
    level: string,
    body: string,
    more: Record<string, Value> = {},
    eventName?: string,
  ) => ({
    timeUnixNano: `${Math.round(ms)}000000`,
    severityNumber: SEVERITY[level] ?? SEVERITY.info,
    severityText: level,
    body: { stringValue: body },
    attributes: attributes({ ...shared, ...more }),
    ...(eventName && { eventName }),
    ...(traceId && { traceId, spanId }),
  });

  return {
    resource: {
      attributes: attributes({
        "service.name": script,
        "cloud.provider": "cloudflare",
      }),
    },
    scopeLogs: [
      {
        scope: { name: "ket-cloudflare-tail" },
        logRecords: [
          ...item.logs.map((l) => record(l.timestamp, l.level, text(l.message))),
          ...item.exceptions.map((e) =>
            record(
              e.timestamp,
              "error",
              e.message ? `${e.name}: ${e.message}` : e.name,
              {
                "exception.type": e.name,
                "exception.message": e.message,
                "exception.stacktrace": e.stack,
              },
              "exception",
            ),
          ),
          record(
            at,
            FAILED.includes(item.outcome) ? "error" : "info",
            [script, kind(event), item.outcome].filter(Boolean).join(" "),
            {
              "cloudflare.cpu_time_ms": item.cpuTime,
              "cloudflare.wall_time_ms": item.wallTime,
              "http.response.status_code": event?.response?.status,
              "messaging.destination.name": event?.queue,
              "messaging.batch.message_count": event?.batchSize,
            },
            "cloudflare.invocation",
          ),
        ],
      },
    ],
  };
}

/** The runs as an OTLP/JSON logs request. */
export function toOtlp(items: TailItem[]) {
  return { resourceLogs: items.map(resourceLogs) };
}

async function send(items: TailItem[], env: Env): Promise<void> {
  const body = JSON.stringify(toOtlp(items));
  let problem = "";

  // Ket writes a repeated request once, so a lost answer is safe to try again
  for (let i = 0; i < ATTEMPTS; i++) {
    try {
      const res = await fetch(env.KET_URL, {
        method: "POST",
        headers: { "content-type": "application/json", authorization: `Bearer ${env.KET_KEY}` },
        body,
      });
      if (res.ok) return;
      problem = `answered ${res.status}: ${(await res.text()).slice(0, 500)}`;
      if (res.status < 500) break;
    } catch (e) {
      problem = `is not reachable: ${e}`;
    }
  }
  // shows in this Worker's own logs
  console.error(
    `Ket (${env.KET_URL}) ${problem}. Check KET_URL and the secret KET_KEY of this Worker.`,
  );
}

export default {
  tail(items: TailItem[], env: Env, ctx: { waitUntil(p: Promise<unknown>): void }): void {
    ctx.waitUntil(send(items, env));
  },
};
