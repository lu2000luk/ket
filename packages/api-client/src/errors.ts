/** The status of each `Ket.Error` code the server documents (01 §9.2), for answers without a problem body. */
const CODE_BY_STATUS: Record<number, string> = {
  400: "invalid_input",
  401: "unauthenticated",
  403: "forbidden",
  404: "not_found",
  405: "method_not_allowed",
  408: "request_timeout",
  409: "conflict",
  410: "gone",
  413: "payload_too_large",
  421: "misdirected_request",
  429: "rate_limited",
  502: "upstream_error",
  503: "unavailable",
  504: "deadline_exceeded",
};

/** How to fix an error: words, and what to act with. `page.path` is a dashboard route with `$org`, `$project`, `$env`. */
export interface Fix {
  text: string;
  command?: string;
  setting?: string;
  page?: { path: string; label: string };
  /** a page below `docs/` */
  docs?: string;
}

const CHECK = "docker compose ps ket && docker compose logs --tail 100 ket";

/**
 * Cause and fix of the codes only this client gives: a request without an answer (`network_error`) and answers that
 * are not Ket's (a proxy's page). Every other code brings its own from the server (`Ket.Error.Fixes`).
 */
export const CLIENT_ERRORS = {
  network_error: {
    cause:
      "Nothing answered at this address: Ket is stopped or restarting, or the network, a VPN, a firewall or the certificate is in the way.",
    fix: {
      text: "Check your connection, then that Ket runs on its server.",
      command: CHECK,
      docs: "hosting/troubleshooting.md#ket-does-not-answer",
    },
  },
  bad_gateway: {
    cause:
      "The proxy in front of Ket answered instead of Ket: Ket is stopped, restarting or overloaded.",
    fix: {
      text: "Wait a moment. When it stays, check that Ket runs and that the proxy points at its port.",
      command: CHECK,
      docs: "hosting/reverse-proxy.md",
    },
  },
  not_ket: {
    cause: "The answer did not come from Ket's API: a proxy or a login page answered.",
    fix: {
      text: "Check the address, and that the proxy in front of Ket passes `/api` through unchanged.",
      docs: "hosting/reverse-proxy.md",
    },
  },
} satisfies Record<string, { cause: string; fix: Fix }>;

/** A 502, 503 or 504 without a problem body: a proxy speaks for a Ket that does not. */
const isGateway = (status: number) => status >= 502 && status <= 504;

export interface KetApiErrorInit {
  code: string;
  message: string;
  status: number;
  details?: Record<string, unknown>;
  requestId?: string | null;
  type?: string;
  retryAfter?: number | null;
  op?: string | null;
  cause?: string | null;
  fix?: Fix | null;
}

/**
 * A failed call, shaped like the server's `%Ket.Error{code, message, details, status}` plus the request id. `status`
 * is 0 for failures that never got an answer (`network_error`, a client-side `invalid_input`).
 */
export class KetApiError extends Error {
  override readonly name = "KetApiError";
  readonly code: string;
  readonly status: number;
  readonly details: Record<string, unknown>;
  readonly requestId: string | null;
  /** `urn:ket:error:<code>` */
  readonly type: string;
  /** seconds, from `retry-after` */
  readonly retryAfter: number | null;
  /** the Op called, when known */
  readonly op: string | null;
  /** why it happened */
  override readonly cause: string | null;
  /** how to fix it */
  readonly fix: Fix | null;

  constructor(init: KetApiErrorInit) {
    super(init.message);
    this.code = init.code;
    this.status = init.status;
    this.details = init.details ?? {};
    this.requestId = init.requestId ?? null;
    this.type = init.type ?? `urn:ket:error:${init.code}`;
    this.retryAfter = init.retryAfter ?? null;
    this.op = init.op ?? null;
    this.cause = init.cause ?? null;
    this.fix = init.fix ?? null;
  }

  /** The server gave no answer: nothing listens, no network, or a proxy speaks for a stopped Ket. */
  get unreachable(): boolean {
    return this.code === "network_error" || this.details.gateway === true;
  }

  /** The error of a request to `baseUrl` that got no answer; `e` is what `fetch` threw ("Failed to fetch"). */
  static fromNetwork(
    e: unknown,
    baseUrl: string,
    extra: { requestId?: string | null; op?: string | null } = {},
  ): KetApiError {
    const server =
      baseUrl || (globalThis as { location?: { origin?: string } }).location?.origin || "";
    return new KetApiError({
      ...extra,
      ...CLIENT_ERRORS.network_error,
      code: "network_error",
      message: server ? `Ket cannot be reached at ${server}` : "Ket cannot be reached",
      status: 0,
      details: { server, reason: e instanceof Error ? e.message : String(e) },
    });
  }

  /** The RFC 9457 problem document the server would send for this error. */
  toProblem(): Record<string, unknown> {
    const p: Record<string, unknown> = {
      type: this.type,
      title: this.message,
      status: this.status,
      code: this.code,
      details: this.details,
    };
    if (this.cause) p.cause = this.cause;
    if (this.fix) p.fix = this.fix;
    if (this.requestId) p.request_id = this.requestId;
    return p;
  }

  toJSON(): Record<string, unknown> {
    return { ...this.toProblem(), op: this.op };
  }

  /** From a problem document (a `/api/v1/batch` item or a response body). */
  static fromProblem(
    problem: unknown,
    status: number,
    extra: { requestId?: string | null; retryAfter?: number | null; op?: string | null } = {},
  ): KetApiError {
    const p = (problem && typeof problem === "object" ? problem : {}) as Record<string, unknown>;
    const st = typeof p.status === "number" ? p.status : status;
    return new KetApiError({
      code: typeof p.code === "string" ? p.code : codeForStatus(st),
      message: typeof p.title === "string" ? p.title : `HTTP ${st}`,
      status: st,
      details:
        p.details && typeof p.details === "object" ? (p.details as Record<string, unknown>) : {},
      cause: typeof p.cause === "string" ? p.cause : null,
      fix: isFix(p.fix) ? p.fix : null,
      requestId: typeof p.request_id === "string" ? p.request_id : (extra.requestId ?? null),
      type: typeof p.type === "string" ? p.type : undefined,
      retryAfter: extra.retryAfter ?? null,
      op: extra.op ?? null,
    });
  }

  /** From an error response; reads the problem+json body when there is one. */
  static async fromResponse(res: Response, op: string | null = null): Promise<KetApiError> {
    const requestId = res.headers.get("x-request-id");
    const ra = Number(res.headers.get("retry-after"));
    const retryAfter = Number.isFinite(ra) && ra > 0 ? ra : null;
    let body: unknown = null;
    if ((res.headers.get("content-type") ?? "").includes("json")) {
      try {
        body = await res.json();
      } catch {
        body = null;
      }
    }
    if (typeof (body as { code?: unknown } | null)?.code === "string")
      return KetApiError.fromProblem(body, res.status, { requestId, retryAfter, op });
    // not Ket's answer: name the proxy instead of a bare "HTTP 502"
    const gateway = isGateway(res.status);
    return new KetApiError({
      ...(gateway ? CLIENT_ERRORS.bad_gateway : CLIENT_ERRORS.not_ket),
      code: codeForStatus(res.status),
      message: gateway ? `Ket does not answer (HTTP ${res.status})` : `HTTP ${res.status}`,
      status: res.status,
      details: gateway ? { gateway: true } : {},
      requestId,
      retryAfter,
      op,
    });
  }
}

const isFix = (f: unknown): f is Fix =>
  !!f && typeof f === "object" && typeof (f as { text?: unknown }).text === "string";

/** The `Ket.Error` code a bare HTTP status stands for. */
export const codeForStatus = (status: number): string =>
  CODE_BY_STATUS[status] ?? (status >= 500 ? "internal" : "invalid_input");

/** `e` is a `KetApiError` (with `code`, when given). */
export const isKetApiError = (e: unknown, code?: string): e is KetApiError =>
  e instanceof KetApiError && (code === undefined || e.code === code);
