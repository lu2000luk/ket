import {
  type AppConnectionValueForAuthProperty,
  PieceAuth,
  Property,
} from "@activepieces/pieces-framework";
import { type Credentials, KetError, problem, type Send } from "./external-script.gen";

const TIMEOUT_MS = 40_000;

export const ketAuth = PieceAuth.CustomAuth({
  required: true,
  description:
    "Create a secret key under Settings → API keys in Ket. The signing secret is only for the trigger.",
  props: {
    url: Property.ShortText({
      displayName: "Ket URL",
      description: "For example https://ket.example.com",
      required: true,
    }),
    apiKey: PieceAuth.SecretText({
      displayName: "API Key",
      description: "A secret key (ket_sk_) or service account token (ket_sat_)",
      required: true,
    }),
    orgId: Property.ShortText({ displayName: "Organization ID", required: true }),
    projectId: Property.ShortText({ displayName: "Project ID", required: true }),
    envId: Property.ShortText({ displayName: "Environment ID", required: true }),
    signingSecret: PieceAuth.SecretText({
      displayName: "Signing Secret",
      description:
        "16 characters or more, the same as in the Activepieces integration of Ket. Only the trigger needs it.",
      required: false,
    }),
  },
  validate: async ({ auth }) => {
    try {
      const c = auth as Connection;
      const res = await sender(c)("GET", `/api/v1/environments/${encodeURIComponent(c.envId)}`);
      if (res.status !== 200) throw problem(res.status, res.body);
      return { valid: true };
    } catch (error) {
      return { valid: false, error: error instanceof Error ? error.message : String(error) };
    }
  },
});

export type Auth = AppConnectionValueForAuthProperty<typeof ketAuth>;
export type Connection = Credentials & { url: string; apiKey: string };

export const connection = (auth: Auth) => auth.props as unknown as Connection;

/** A client of Ket's REST API; an error status is an answer, no answer throws. */
export function sender(c: Pick<Connection, "url" | "apiKey">): Send {
  return async (method, path, body) => {
    let res: Response;
    try {
      res = await fetch(c.url.replace(/\/+$/, "") + path, {
        method,
        headers: {
          accept: "application/json",
          authorization: `Bearer ${c.apiKey}`,
          ...(body ? { "content-type": "application/json" } : {}),
        },
        body: body ? JSON.stringify(body) : undefined,
        redirect: "manual", // the key goes to this address only
        signal: AbortSignal.timeout(TIMEOUT_MS),
      });
    } catch {
      throw new KetError(
        `Ket did not answer at ${c.url}. Check the Ket URL of the connection and that Ket runs.`,
      );
    }
    const text = await res.text();
    try {
      return { status: res.status, body: text ? JSON.parse(text) : null };
    } catch {
      return { status: res.status, body: text };
    }
  };
}
