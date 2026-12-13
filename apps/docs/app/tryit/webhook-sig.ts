// Standard Webhooks signing and verification with WebCrypto (30 §8.7), as Ket signs its deliveries
// (`Ket.Webhooks.sign/4`) and as `Ket.Webhooks.Verify` checks the `standard_webhooks` scheme: HMAC-SHA256 with the
// base64-decoded part of the `whsec_` secret over `<id>.<timestamp>.<body>`, `v1,<base64>` signatures (several,
// space-separated, after a rotation), timestamps within 5 minutes. Both sides read one vector file
// (`server/test/fixtures/webhooks/standard_webhooks.json`).
export const TOLERANCE_S = 300;

export type VerifyResult = "ok" | "missing_signature" | "stale_timestamp" | "bad_signature";

export interface Check {
  name: "headers" | "timestamp" | "signature";
  ok: boolean;
  detail: string;
}

const enc = new TextEncoder();
const b64 = (b: Uint8Array) => btoa(String.fromCharCode(...b));
const unb64 = (s: string) => Uint8Array.from(atob(s), (c) => c.charCodeAt(0));

/** A new endpoint secret like `Ket.Webhooks.generate_secret/0`: `whsec_` + base64 of 32 random bytes. */
export const newSecret = () => `whsec_${b64(crypto.getRandomValues(new Uint8Array(32)))}`;

/** The key of a `whsec_` secret, or null when it is not one. */
function key(secret: string): Uint8Array | null {
  if (!secret.startsWith("whsec_")) return null;
  try {
    return unb64(secret.slice(6));
  } catch {
    return null;
  }
}

async function mac(k: Uint8Array, data: string): Promise<string> {
  const ck = await crypto.subtle.importKey(
    "raw",
    k as Uint8Array<ArrayBuffer>,
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  return b64(new Uint8Array(await crypto.subtle.sign("HMAC", ck, enc.encode(data))));
}

/** `v1,<base64>` of one secret. */
export async function sign(secret: string, id: string, ts: number, body: string): Promise<string> {
  const k = key(secret);
  if (!k) throw new Error("the secret must start with whsec_ followed by base64");
  return `v1,${await mac(k, `${id}.${ts}.${body}`)}`;
}

/** The headers of a delivery, every secret's signature in order (the new one first after a rotation). */
export async function headers(
  secrets: string[],
  id: string,
  ts: number,
  body: string,
): Promise<Record<string, string>> {
  const sigs = await Promise.all(secrets.map((s) => sign(s, id, ts, body)));
  return {
    "webhook-id": id,
    "webhook-timestamp": String(ts),
    "webhook-signature": sigs.join(" "),
  };
}

/** Constant-time string comparison. */
function same(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let d = 0;
  for (let i = 0; i < a.length; i++) d |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return d === 0;
}

/** The receiver's checks in order; the first failure decides, as in `Ket.Webhooks.Verify.check/5`. */
export async function verify(
  h: Record<string, string>,
  body: string,
  secret: string,
  now: number,
): Promise<{ result: VerifyResult; checks: Check[] }> {
  const lower = Object.fromEntries(Object.entries(h).map(([k, v]) => [k.toLowerCase(), v.trim()]));
  const sigs = (lower["webhook-signature"] ?? "")
    .split(" ")
    .filter((s) => s.startsWith("v1,"))
    .map((s) => s.slice(3));
  const id = lower["webhook-id"] ?? "";
  const tsRaw = lower["webhook-timestamp"] ?? "";
  const checks: Check[] = [];
  if (!id || !sigs.length || !/^-?\d+$/.test(tsRaw)) {
    checks.push({
      name: "headers",
      ok: false,
      detail: "webhook-id, webhook-timestamp and a v1 webhook-signature are required",
    });
    return { result: "missing_signature", checks };
  }
  checks.push({
    name: "headers",
    ok: true,
    detail: sigs.length > 1 ? `${sigs.length} signatures` : "1 signature",
  });
  const ts = Number(tsRaw);
  const skew = now - ts;
  if (Math.abs(skew) > TOLERANCE_S) {
    checks.push({
      name: "timestamp",
      ok: false,
      detail: `${Math.abs(skew)} s ${skew > 0 ? "old" : "ahead"}; at most ${TOLERANCE_S} s`,
    });
    return { result: "stale_timestamp", checks };
  }
  checks.push({ name: "timestamp", ok: true, detail: `${Math.abs(skew)} s from now` });
  const k = key(secret);
  const expected = k ? await mac(k, `${id}.${ts}.${body}`) : null;
  const hit = expected !== null && sigs.some((s) => same(s, expected));
  checks.push({
    name: "signature",
    ok: hit,
    detail: hit ? "matches" : k ? "no signature matches the secret" : "not a whsec_ secret",
  });
  return { result: hit ? "ok" : "bad_signature", checks };
}

/** Verification code next to the panel: the same checks in Node, Python and Go. */
export const VERIFY_SAMPLES = [
  {
    id: "node",
    label: "Node",
    code: `import { createHmac, timingSafeEqual } from "node:crypto";

// headers: the request's (lowercase names); body: the raw request body as a string
export function verify(headers, body, secret) {
  const id = headers["webhook-id"];
  const ts = Number(headers["webhook-timestamp"]);
  if (Math.abs(Date.now() / 1000 - ts) > 300) throw new Error("stale timestamp");
  const key = Buffer.from(secret.slice("whsec_".length), "base64");
  const want = createHmac("sha256", key).update(\`\${id}.\${ts}.\${body}\`).digest();
  const ok = headers["webhook-signature"].split(" ").some((s) => {
    const got = Buffer.from(s.slice(3), "base64");
    return s.startsWith("v1,") && got.length === want.length && timingSafeEqual(got, want);
  });
  if (!ok) throw new Error("bad signature");
  return JSON.parse(body);
}`,
  },
  {
    id: "python",
    label: "Python",
    code: `import base64, hashlib, hmac, json, time

def verify(headers: dict, body: str, secret: str):
    msg_id = headers["webhook-id"]
    ts = int(headers["webhook-timestamp"])
    if abs(time.time() - ts) > 300:
        raise ValueError("stale timestamp")
    key = base64.b64decode(secret.removeprefix("whsec_"))
    want = base64.b64encode(
        hmac.new(key, f"{msg_id}.{ts}.{body}".encode(), hashlib.sha256).digest()
    ).decode()
    sigs = [s[3:] for s in headers["webhook-signature"].split(" ") if s.startswith("v1,")]
    if not any(hmac.compare_digest(s, want) for s in sigs):
        raise ValueError("bad signature")
    return json.loads(body)`,
  },
  {
    id: "go",
    label: "Go",
    code: `import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"errors"
	"fmt"
	"math"
	"net/http"
	"strconv"
	"strings"
	"time"
)

func Verify(h http.Header, body []byte, secret string) error {
	id, tsRaw := h.Get("webhook-id"), h.Get("webhook-timestamp")
	ts, err := strconv.ParseInt(tsRaw, 10, 64)
	if err != nil || math.Abs(float64(time.Now().Unix()-ts)) > 300 {
		return errors.New("stale timestamp")
	}
	key, err := base64.StdEncoding.DecodeString(strings.TrimPrefix(secret, "whsec_"))
	if err != nil {
		return err
	}
	m := hmac.New(sha256.New, key)
	fmt.Fprintf(m, "%s.%d.%s", id, ts, body)
	want := base64.StdEncoding.EncodeToString(m.Sum(nil))
	for _, s := range strings.Split(h.Get("webhook-signature"), " ") {
		if strings.HasPrefix(s, "v1,") && hmac.Equal([]byte(s[3:]), []byte(want)) {
			return nil
		}
	}
	return errors.New("bad signature")
}`,
  },
] as const;
