// Generated secrets (11 §12.3 rows 5b–7). Values only ever travel to docker on stdin.
import { generateKeyPairSync, randomBytes, sign } from "node:crypto";
import { names, type Secret } from "./model.ts";

/** `KET_SECRET_KEY_BASE`: 64 random bytes. */
export const genKeyBase = (): string => randomBytes(64).toString("base64");

/** `KET_ENCRYPTION_KEYS`: one 32-byte key, kid `k1`. */
export const genKeyring = (): string => `k1:${randomBytes(32).toString("base64")}`;

/** Database passwords: hex, so they need no escaping in URLs, SQL or shells. */
export const genPassword = (): string => randomBytes(24).toString("hex");

/**
 * sqld (libsql-server) auth: an Ed25519 key pair; the public key (PEM) is sqld's `SQLD_AUTH_JWT_KEY_FILE`, the
 * token is a read-write JWT signed with the private key, which is then dropped.
 */
export function genLibsqlAuth(): { publicPem: string; token: string } {
  const { publicKey, privateKey } = generateKeyPairSync("ed25519");
  const enc = (s: string) => Buffer.from(s, "utf8").toString("base64url");
  const head = enc(JSON.stringify({ alg: "EdDSA", typ: "JWT" }));
  const body = enc(JSON.stringify({ a: "rw", iat: Math.floor(Date.now() / 1000) }));
  const sig = sign(null, Buffer.from(`${head}.${body}`, "utf8"), privateKey).toString("base64url");
  const publicPem = String(publicKey.export({ type: "spki", format: "pem" }));
  return { publicPem, token: `${head}.${body}.${sig}` };
}

/**
 * Secret files of a managed Postgres or Turso app DB (11 §12.3 row 5b): the database's own credential and the
 * `KET_APP_DB_URL` that carries it. They are generated together (questions, and a bill whose files are missing).
 */
export function managedAppSecrets(
  kind: "postgres" | "turso",
  name: string,
): Record<string, Secret> {
  const n = names(name);
  if (kind === "postgres") {
    const pw = genPassword();
    return {
      "postgres-password": { value: pw, source: "generated" },
      KET_APP_DB_URL: { value: `postgres://ket:${pw}@${n.postgres}:5432/ket`, source: "generated" },
    };
  }
  const auth = genLibsqlAuth();
  return {
    "libsql-jwt-key.pem": { value: auth.publicPem, source: "generated" },
    // plain HTTP inside the install network (Ket.Repo: tls=false)
    KET_APP_DB_URL: {
      value: `libsql://${n.libsql}:8080?authToken=${auth.token}&tls=false`,
      source: "generated",
    },
  };
}
