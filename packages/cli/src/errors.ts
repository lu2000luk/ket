// What the CLI prints when something fails (#616): what happened, why, and how to fix it. `CliError` is a failure the
// CLI finds itself, `ApiError` one the server answered (its problem body carries `cause` and `fix`), `networkError`
// a request that got no answer at all.

export interface Fix {
  text: string;
  command?: string;
  setting?: string;
  page?: { path: string; label: string };
  docs?: string;
}

/** A failure found by the CLI: `message` says what happened and why, `fix` what to do. */
export class CliError extends Error {
  readonly fix: string;
  constructor(message: string, fix: string) {
    super(message);
    this.fix = fix;
  }
}

export class ApiError extends Error {
  readonly status: number;
  readonly code: string;
  readonly details?: unknown;
  readonly why?: string;
  readonly fix?: Fix;
  constructor(
    status: number,
    code: string,
    message: string,
    details?: unknown,
    why?: string,
    fix?: Fix,
  ) {
    super(message);
    this.status = status;
    this.code = code;
    this.details = details;
    this.why = why;
    this.fix = fix;
  }
}

const DOCKER = "docker compose ps ket && docker compose logs --tail 100 ket";

// Node's fetch hides the reason in `cause`: `TypeError: fetch failed` says nothing by itself
const NETWORK: [RegExp, string, string][] = [
  [
    /ECONNREFUSED/,
    "nothing listens at this address: Ket is stopped, still starting, or on another port",
    `start or check it on its server: ${DOCKER}`,
  ],
  [
    /ENOTFOUND|EAI_AGAIN/,
    "the host name does not resolve",
    "check the spelling of the address (--url, KET_URL, or url in ket.config), your DNS and your VPN",
  ],
  [
    /CERT|SELF_SIGNED|UNABLE_TO_VERIFY|ALTNAME/,
    "the certificate of the server is not trusted, or is for another name",
    "use the address the certificate names; for your own CA set NODE_EXTRA_CA_CERTS=/path/ca.pem",
  ],
  [
    /EPROTO|WRONG_VERSION|SSL/,
    "the server does not speak HTTPS at this address",
    "use http:// for a server without a certificate, or the address of the proxy in front of it",
  ],
  [
    /TIMEOUT|ETIMEDOUT|EHOSTUNREACH|ENETUNREACH/,
    "the server did not answer in time: a firewall, a VPN that is off, or no network",
    "check that this machine reaches it: curl -I <address>",
  ],
];

/** The error of a request to `url` that got no answer. */
export function networkError(url: string, e: unknown): ApiError {
  const c = (e as { cause?: { code?: string; message?: string } }).cause;
  const raw = `${c?.code ?? ""} ${c?.message ?? ""} ${(e as Error).message ?? e}`;
  const hit = NETWORK.find(([re]) => re.test(raw));
  return new ApiError(
    0,
    "network_error",
    `the Ket server at ${url} cannot be reached`,
    { reason: c?.code ?? (e as Error).message },
    hit?.[1] ?? "the connection broke before an answer arrived",
    { text: hit?.[2] ?? `check the address and that Ket runs: ${DOCKER}` },
  );
}

/** Why and fix for an answer without a problem body: a proxy's page, not Ket's. */
function bare(status: number): { why: string; fix: string } {
  if (status === 401)
    return { why: "the token was revoked or has expired", fix: "log in again: ket login" };
  if (status === 404)
    return {
      why: "this address is not a Ket server, or the server is older than this CLI",
      fix: "check --url (or KET_URL), and compare the versions: ket --version",
    };
  if (status >= 502 && status <= 504)
    return {
      why: "a proxy answered instead of Ket: Ket is stopped, restarting or overloaded",
      fix: `check it on its server: ${DOCKER}`,
    };
  if (status === 413)
    return {
      why: "a proxy in front of Ket limits the size of uploads",
      fix: "raise its body limit (docs/hosting/reverse-proxy.md)",
    };
  return {
    why: "the answer did not come from Ket's API",
    fix: "check --url (or KET_URL) and any proxy in front of the server",
  };
}

const fieldErrors = (details: unknown): string[] => {
  const errors = (details as { errors?: unknown } | undefined)?.errors;
  if (!Array.isArray(errors)) return [];
  return errors.map((x: { path?: unknown; message?: unknown }) =>
    [String(x.path ?? "").replace(/^#?\//, ""), String(x.message ?? "")].filter(Boolean).join(": "),
  );
};

/** The lines of a failure, for stderr. */
export function errorText(e: unknown, url?: string): string {
  if (e instanceof CliError) return `error: ${e.message}\n  Fix: ${e.fix}\n`;
  if ((e as { code?: string }).code === "ENOENT")
    return `error: ${(e as Error).message}\n  Fix: check the path; it is relative to the folder you run ket in\n`;
  if (!(e instanceof ApiError))
    return `error: ${e instanceof Error ? e.message : String(e)}\n  Fix: run it again; when it repeats, report it with this message and ket --version\n`;
  const b = bare(e.status);
  const id = (e.details as { request_id?: unknown } | undefined)?.request_id;
  const out = [`error: ${e.code}: ${e.message}`, ...fieldErrors(e.details).map((x) => `  - ${x}`)];
  out.push(`  Why: ${e.why ?? b.why}`);
  // a token problem is solved here, not on the dashboard
  if (e.code === "unauthenticated")
    out.push("  Fix: log in again (ket login), or set KET_TOKEN to an active token");
  else out.push(`  Fix: ${e.fix?.text ?? b.fix}`);
  if (e.fix?.setting) out.push(`  Setting: ${e.fix.setting}`);
  if (e.fix?.command) out.push(`  Run: ${e.fix.command}`);
  if (e.fix?.page && url && !e.fix.page.path.includes("$"))
    out.push(`  Open: ${url}${e.fix.page.path}`);
  if (typeof id === "string") out.push(`  Request: ${id}`);
  return `${out.join("\n")}\n`;
}
