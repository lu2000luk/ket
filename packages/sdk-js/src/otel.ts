// `@ket/js/otel` (21 §6.2): for apps that already run OpenTelemetry JS. An exporter to Ket's OTLP receiver, the
// 21 §6.1 resource attributes, and `useOtelContext`, which makes `@ket/js` (events' `$trace_id`, `traceparent` on
// Ket's own calls) read the active OpenTelemetry span instead of its own tracer. No OpenTelemetry dependency: the
// shapes it reads are duck-typed.
import { type Ctx, kv, nanos, resource, setContextProvider } from "./tracing.ts";
import type { Ket, KetPluginApi } from "./types.ts";

/** The part of `@opentelemetry/api` this reads. */
export interface OtelApiLike {
  trace: {
    getActiveSpan():
      | { spanContext(): { traceId: string; spanId: string; traceFlags?: number } }
      | undefined;
  };
}

type HrTime = [number, number];

/** The part of an SDK `ReadableSpan` this exports. */
export interface ReadableSpanLike {
  name: string;
  kind: number;
  spanContext(): { traceId: string; spanId: string };
  parentSpanId?: string;
  parentSpanContext?: { spanId: string };
  startTime: HrTime;
  endTime: HrTime;
  attributes: Record<string, unknown>;
  events: { name: string; time: HrTime; attributes?: Record<string, unknown> }[];
  status: { code: number; message?: string };
  resource?: { attributes: Record<string, unknown> };
  instrumentationScope?: { name: string; version?: string };
  instrumentationLibrary?: { name: string; version?: string };
}

const ZERO = "0000000000000000";

/** Makes `@ket/js` read the active OpenTelemetry span; returns the undo. */
export function useOtelContext(otel: OtelApiLike): () => void {
  setContextProvider((): Ctx | undefined => {
    const c = otel.trace.getActiveSpan()?.spanContext();
    return c && c.spanId !== ZERO ? { traceId: c.traceId, spanId: c.spanId } : undefined;
  });
  return () => setContextProvider(undefined);
}

/** The 21 §6.1 resource attributes of `ket`'s session (`new Resource(ketResource(ket))`). */
export function ketResource(ket: Ket, service?: string): Record<string, unknown> {
  let a: KetPluginApi | undefined;
  ket.use((x) => {
    a = x;
  });
  return a ? { ...resource(a, service), "telemetry.sdk.name": "opentelemetry" } : {};
}

const hr = (t: HrTime) => `${t[0]}${String(t[1]).padStart(9, "0")}`.replace(/^0+(?=\d)/, "");
const ms = (t: HrTime) => nanos(t[0] * 1000 + t[1] / 1e6);

/** One OTLP/HTTP JSON request for SDK spans, grouped by resource and scope. */
export function otlpJson(spans: ReadableSpanLike[]): unknown {
  const byRes = new Map<unknown, Map<string, ReadableSpanLike[]>>();
  for (const s of spans) {
    const scope = s.instrumentationScope ?? s.instrumentationLibrary ?? { name: "" };
    const m = byRes.get(s.resource) ?? new Map<string, ReadableSpanLike[]>();
    byRes.set(s.resource, m);
    const k = `${scope.name}\u0000${scope.version ?? ""}`;
    m.set(k, [...(m.get(k) ?? []), s]);
  }
  return {
    resourceSpans: [...byRes].map(([res, scopes]) => ({
      resource: { attributes: kv((res as ReadableSpanLike["resource"])?.attributes ?? {}) },
      scopeSpans: [...scopes].map(([k, ss]) => {
        const [name, version] = k.split("\u0000");
        return {
          scope: { name, ...(version ? { version } : {}) },
          spans: ss.map((s) => {
            const c = s.spanContext();
            const parent = s.parentSpanContext?.spanId ?? s.parentSpanId;
            return {
              traceId: c.traceId,
              spanId: c.spanId,
              ...(parent ? { parentSpanId: parent } : {}),
              name: s.name,
              // OTel JS SpanKind starts at 0 (internal); OTLP's at 1
              kind: s.kind + 1,
              startTimeUnixNano: hr(s.startTime),
              endTimeUnixNano: hr(s.endTime),
              attributes: kv(s.attributes),
              events: s.events.map((e) => ({
                name: e.name,
                timeUnixNano: ms(e.time),
                attributes: kv(e.attributes ?? {}),
              })),
              status: {
                code: s.status.code,
                ...(s.status.message ? { message: s.status.message } : {}),
              },
            };
          }),
        };
      }),
    })),
  };
}

export interface KetExporterOptions {
  /** Ket's host, e.g. "https://ket.example.com". */
  host: string;
  /** A publishable (browser) or secret key. */
  key: string;
}

/** A `SpanExporter` for `BatchSpanProcessor` that sends to Ket's OTLP receiver. */
export function ketOtlpExporter(o: KetExporterOptions) {
  const url = `${o.host.replace(/\/$/, "")}/otlp/v1/traces`;
  let pending = Promise.resolve();
  return {
    export(spans: ReadableSpanLike[], done: (r: { code: number; error?: Error }) => void): void {
      const p = fetch(url, {
        method: "POST",
        headers: { "content-type": "application/json", authorization: `Bearer ${o.key}` },
        body: JSON.stringify(otlpJson(spans)),
        keepalive: true,
      }).then(
        (r) => done(r.ok ? { code: 0 } : { code: 1, error: new Error(`OTLP export: ${r.status}`) }),
        (e) => done({ code: 1, error: e as Error }),
      );
      pending = pending.then(() => p);
    },
    forceFlush: () => pending,
    shutdown: () => pending,
  };
}
