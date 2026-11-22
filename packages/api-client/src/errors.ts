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

export interface KetApiErrorInit {
  code: string;
  message: string;
  status: number;
  details?: Record<string, unknown>;
  requestId?: string | null;
  type?: string;
  retryAfter?: number | null;
  op?: string | null;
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

  constructor(init: KetApiErrorInit) {
    super(init.message);
    this.code = init.code;
    this.status = init.status;
    this.details = init.details ?? {};
    this.requestId = init.requestId ?? null;
    this.type = init.type ?? `urn:ket:error:${init.code}`;
    this.retryAfter = init.retryAfter ?? null;
    this.op = init.op ?? null;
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
    return KetApiError.fromProblem(body, res.status, { requestId, retryAfter, op });
  }
}

/** The `Ket.Error` code a bare HTTP status stands for. */
export const codeForStatus = (status: number): string =>
  CODE_BY_STATUS[status] ?? (status >= 500 ? "internal" : "invalid_input");

/** `e` is a `KetApiError` (with `code`, when given). */
export const isKetApiError = (e: unknown, code?: string): e is KetApiError =>
  e instanceof KetApiError && (code === undefined || e.code === code);
