// Security headers of every server response (30 §12.1): the Docker image is served on Ket's own origin, so HTML
// injection in rendered docs must not run with the dashboard's rights. `'unsafe-inline'` is React Router's hydration
// script; `'unsafe-eval'` and `blob:` workers are the in-browser mock of the try-it panels (#603).
const CSP =
  "default-src 'self'; script-src 'self' 'unsafe-inline' 'unsafe-eval'; style-src 'self' 'unsafe-inline'; img-src 'self' data: https:; connect-src 'self'; worker-src 'self' blob:; frame-ancestors 'self'; base-uri 'self'";

export const SECURITY: Record<string, string> = {
  "Content-Security-Policy": CSP,
  "X-Content-Type-Options": "nosniff",
  "Referrer-Policy": "strict-origin-when-cross-origin",
};

/** The response with SECURITY set; a copy when its headers are immutable (`Response.redirect`, fetched bodies). */
export function withSecurity(res: Response): Response {
  let out = res;
  try {
    for (const [k, v] of Object.entries(SECURITY)) out.headers.set(k, v);
  } catch {
    out = new Response(res.body, res);
    for (const [k, v] of Object.entries(SECURITY)) out.headers.set(k, v);
  }
  return out;
}
