// Security headers of every target (30 §12.1): host files for the static files (adapters/), the root middleware for
// every server response (Docker, the Pages, Netlify and Vercel functions), since hosts skip their header files there.

/** React Router's hydration data is an inline script; the try-it script runner evaluates code in a worker. */
export const CSP =
  "default-src 'self'; script-src 'self' 'unsafe-inline' 'unsafe-eval'; style-src 'self' 'unsafe-inline'; img-src 'self' data: https:; connect-src 'self'; worker-src 'self' blob:; frame-ancestors 'self'; base-uri 'self'";

export const SECURITY: Record<string, string> = {
  "Content-Security-Policy": CSP,
  "X-Content-Type-Options": "nosniff",
  "Referrer-Policy": "strict-origin-when-cross-origin",
};

/** Adds the security headers a response does not set itself. */
export function secure(res: Response): Response {
  const add = (r: Response) => {
    for (const [k, v] of Object.entries(SECURITY)) if (!r.headers.has(k)) r.headers.set(k, v);
    return r;
  };
  try {
    return add(res);
  } catch {
    // immutable headers (a response passed through from fetch)
    return add(new Response(res.body, res));
  }
}

/** `secure` under the name check:serve and its tests use (#608). */
export const withSecurity = secure;
