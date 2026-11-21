import { b64, byteLen } from "./util.ts";

/** One env identity secret (01 §4.7), as revealed in the dashboard. */
export interface IdentitySecret {
  /** The environment id the token is for (`env_…`). */
  env: string;
  kid: string;
  secret: string;
}

export interface MintOptions {
  /** Lifetime in seconds, 1 to 7 days; default 24 h. */
  ttlS?: number;
  /** Issue time (unix seconds); default now. */
  now?: number;
}

const MAX_TTL = 7 * 86_400;
const te = new TextEncoder();
const b64u = (b: Uint8Array) => b64(b).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
const part = (o: object) => b64u(te.encode(JSON.stringify(o)));

/**
 * A Ket user token (01 §4.7): compact JWS, HS256 over the secret's bytes, `kid` in the header and the claims.
 * This is the token `Ket.Keys.UserToken.verify/4` accepts. WebCrypto only, so it runs on Node and edge runtimes.
 */
export async function mintUserToken(
  s: IdentitySecret,
  appUserId: string,
  o: MintOptions = {},
): Promise<string> {
  const ttl = o.ttlS ?? 86_400;
  if (!Number.isInteger(ttl) || ttl <= 0 || ttl > MAX_TTL)
    throw new RangeError("ttlS must be an integer from 1 to 604800 (7 days)");
  if (typeof appUserId !== "string" || !appUserId || byteLen(appUserId) > 200)
    throw new TypeError("appUserId must be a string of 1 to 200 bytes");
  const iat = o.now ?? Math.floor(Date.now() / 1000);
  const claims = { sub: appUserId, env: s.env, iat, exp: iat + ttl, kid: s.kid };
  const input = `${part({ alg: "HS256", typ: "JWT", kid: s.kid })}.${part(claims)}`;
  const key = await crypto.subtle.importKey(
    "raw",
    te.encode(s.secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const sig = await crypto.subtle.sign("HMAC", key, te.encode(input));
  return `${input}.${b64u(new Uint8Array(sig))}`;
}
