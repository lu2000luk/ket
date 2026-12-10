// @ket/otel (21 §6.4): one call configures the OpenTelemetry Node SDK and its auto-instrumentation, exports traces
// and logs to Ket's OTLP receiver with the `sk` key, sets the 21 §6.1 resource attributes and a parent-based ratio
// sampler from the env's tracing settings, and returns a shutdown function. Standard `OTEL_*` variables still
// override everything. While a span is active, `@ket/js/node` and `@ket/api` calls carry its `traceparent` (21 §6.5).
// The OpenTelemetry packages are optional peer dependencies, loaded on demand.

export interface KetOtelConfig {
  /** A `ket_sk_` key; default `KET_SECRET_KEY` (or `KET_KEY`). */
  key?: string;
  /** Ket's host, e.g. "https://ket.example.com"; default `KET_HOST`. */
  host?: string;
  /** `service.name`; `OTEL_SERVICE_NAME` wins. Default `npm_package_name`, else "node". */
  service?: string;
  /** `service.version`; default `npm_package_version`. */
  version?: string;
  /** `deployment.environment.name`; default `NODE_ENV`. */
  environment?: string;
  /** Share of root traces kept (0..1); default the env's `tracing.sample`, else 1. */
  sample?: number;
  /** Auto-instrumentations; default `getNodeAutoInstrumentations()`. */
  instrumentations?: unknown[];
  /** Exports logs through the OTel logs bridge; default true. */
  logs?: boolean;
  /** `false` turns tracing off whatever the env says. */
  tracing?: boolean;
  /** Read the env's tracing settings from `GET /f/v1/bootstrap` (default true); off skips `enabled` and `sample`. */
  envSettings?: boolean;
}

export interface Resolved {
  enabled: boolean;
  tracesUrl?: string;
  logsUrl?: string;
  headers?: Record<string, string>;
  sample?: number;
  resource: Record<string, string>;
  logs: boolean;
}

type Env = Record<string, string | undefined>;

/** The env's tracing settings (21 §6.1) as the bootstrap delivers them; `undefined` when unreachable. */
export async function envSettings(
  host: string,
  key: string,
  f: typeof fetch = fetch,
): Promise<{ enabled: boolean; sample?: number; service?: string | null } | undefined> {
  try {
    const r = await f(`${host.replace(/\/$/, "")}/f/v1/bootstrap`, {
      headers: { authorization: `Bearer ${key}` },
      signal: AbortSignal.timeout(5_000),
    });
    return r.ok ? ((await r.json()) as { tracing?: { enabled: boolean } }).tracing : undefined;
  } catch {
    return undefined;
  }
}

/** What `initTracing` configures, from the config, the environment and the env's settings (pure). */
export function resolve(
  c: KetOtelConfig,
  env: Env,
  settings?: { enabled: boolean; sample?: number; service?: string | null },
): Resolved {
  const key = c.key ?? env.KET_SECRET_KEY ?? env.KET_KEY;
  const host = (c.host ?? env.KET_HOST)?.replace(/\/$/, "");
  const resource: Record<string, string> = {
    "service.name":
      env.OTEL_SERVICE_NAME ?? c.service ?? settings?.service ?? env.npm_package_name ?? "node",
    "telemetry.distro.name": "@ket/otel",
    "telemetry.distro.version": "0.1.0",
    "ket.source": "sdk:node",
  };
  const version = c.version ?? env.npm_package_version;
  if (version) resource["service.version"] = version;
  const environment = c.environment ?? env.NODE_ENV;
  if (environment) resource["deployment.environment.name"] = environment;
  const off =
    c.tracing === false || env.OTEL_SDK_DISABLED === "true" || (settings && !settings.enabled);
  const any = env.OTEL_EXPORTER_OTLP_ENDPOINT;
  const own = (signal: string, specific?: string) =>
    specific || any ? undefined : host ? `${host}/otlp/v1/${signal}` : undefined;
  return {
    enabled: !off && !!(key || env.OTEL_EXPORTER_OTLP_HEADERS) && !!(host || any),
    tracesUrl: own("traces", env.OTEL_EXPORTER_OTLP_TRACES_ENDPOINT),
    logsUrl: own("logs", env.OTEL_EXPORTER_OTLP_LOGS_ENDPOINT),
    headers:
      env.OTEL_EXPORTER_OTLP_HEADERS || !key ? undefined : { authorization: `Bearer ${key}` },
    sample: env.OTEL_TRACES_SAMPLER ? undefined : (c.sample ?? settings?.sample ?? 1),
    resource,
    logs: c.logs !== false,
  };
}

const TRACE_HEADERS = Symbol.for("ket.trace.headers");
// a non-literal specifier: the peers are optional, so TypeScript must not resolve them
const load = (m: string) => import(m) as Promise<Record<string, unknown>>;
type Ctor = new (...a: unknown[]) => Record<string, (...a: unknown[]) => unknown>;
type Fn = (...a: unknown[]) => unknown;

/**
 * Starts tracing and returns the shutdown function (flushes and stops the SDK). A no-op shutdown when tracing is
 * off (`tracing: false`, `OTEL_SDK_DISABLED`, the env's `enabled: false`) or no key and host are known.
 */
export async function initTracing(c: KetOtelConfig = {}): Promise<() => Promise<void>> {
  const env = process.env;
  const key = c.key ?? env.KET_SECRET_KEY ?? env.KET_KEY;
  const host = c.host ?? env.KET_HOST;
  const settings =
    c.envSettings !== false && key && host ? await envSettings(host, key) : undefined;
  const r = resolve(c, env, settings);
  if (!r.enabled) return async () => {};

  const [node, res, traces, api] = await Promise.all([
    load("@opentelemetry/sdk-node"),
    load("@opentelemetry/resources"),
    load("@opentelemetry/exporter-trace-otlp-http"),
    load("@opentelemetry/api"),
  ]);
  const opts: Record<string, unknown> = {
    // the default resource (host, process, OTEL_RESOURCE_ATTRIBUTES) under Ket's attributes
    resource: ((res.defaultResource as Fn)() as { merge(o: unknown): unknown }).merge(
      (res.resourceFromAttributes as Fn)(r.resource),
    ),
    traceExporter: new (traces.OTLPTraceExporter as Ctor)({ url: r.tracesUrl, headers: r.headers }),
    instrumentations: c.instrumentations ?? [
      (
        (await load("@opentelemetry/auto-instrumentations-node")).getNodeAutoInstrumentations as Fn
      )(),
    ],
  };
  if (r.sample !== undefined) {
    const t = await load("@opentelemetry/sdk-trace");
    opts.sampler = new (t.ParentBasedSampler as Ctor)({
      root: new (t.TraceIdRatioBasedSampler as Ctor)(r.sample),
    });
  }
  if (r.logs) {
    const [logs, logExp] = await Promise.all([
      load("@opentelemetry/sdk-logs"),
      load("@opentelemetry/exporter-logs-otlp-http"),
    ]);
    opts.logRecordProcessors = [
      new (logs.BatchLogRecordProcessor as Ctor)(
        new (logExp.OTLPLogExporter as Ctor)({ url: r.logsUrl, headers: r.headers }),
      ),
    ];
  }
  const sdk = new (node.NodeSDK as Ctor)(opts);
  sdk.start();

  // 21 §6.5: Ket SDK calls made inside a span carry its traceparent and tracestate
  const propagation = api.propagation as {
    inject(ctx: unknown, carrier: Record<string, string>): void;
  };
  const context = api.context as { active(): unknown };
  const g = globalThis as Record<symbol, unknown>;
  g[TRACE_HEADERS] = () => {
    const carrier: Record<string, string> = {};
    propagation.inject(context.active(), carrier);
    return carrier;
  };
  return async () => {
    delete g[TRACE_HEADERS];
    await sdk.shutdown();
  };
}
