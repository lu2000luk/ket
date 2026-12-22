// What an error says to a person (#616): what happened, why and how to fix it. The server and @ket/api send cause and
// fix with every code (`Ket.Error.Fixes`, `CLIENT_ERRORS`); this adds the errors only the dashboard knows.
import type { Fix } from "@ket/api";
import { ApiError } from "./api";
import { t } from "./i18n";

export interface Explained {
  message: string;
  cause: string | null;
  fix: Fix | null;
  /** the failing fields of an `invalid_input`, `name: what is wrong` */
  fields: string[];
}

/** A part of the app that did not load: an old tab after an upgrade, or no connection. Only a reload helps. */
export const isChunkError = (err: unknown): boolean =>
  err instanceof Error &&
  /dynamically imported module|importing a module script|Unable to preload CSS/i.test(err.message);

export function errorMessage(err: unknown): string {
  if (typeof err === "string") return err;
  if (isChunkError(err)) return t("error.chunk");
  if (err instanceof Error) return err.message;
  return t("error.unknown");
}

/** `details.errors` of an `invalid_input` (or the `violations` of a refused key) as lines a person reads. */
export function fieldErrors(err: unknown): string[] {
  const errors = err instanceof ApiError ? (err.details?.errors ?? err.details?.violations) : null;
  if (!Array.isArray(errors)) return [];
  return errors.flatMap((x: unknown) => {
    if (typeof x === "string") return [x];
    const { path, message } = (x ?? {}) as { path?: unknown; message?: unknown };
    const field = String(path ?? "").replace(/^\//, "");
    const line = [field, String(message ?? "")].filter(Boolean).join(": ");
    return line ? [line] : [];
  });
}

/** `crash`: the error broke the page (a route boundary), so an unknown one is a bug and not a check that failed. */
export function explainError(err: unknown, crash = false): Explained {
  const message = errorMessage(err);
  if (err instanceof ApiError) {
    const fields = fieldErrors(err);
    const { cause, fix } = err;
    // the message of a refused value already names the field and what it takes
    if (err.code === "invalid_input" && !fix?.page && !fix?.command && !fix?.setting)
      return { message, cause: null, fix: null, fields };
    return { message, cause, fix, fields };
  }
  if (isChunkError(err))
    return {
      message,
      cause: t("error.chunk_cause"),
      fix: { text: t("error.chunk_fix") },
      fields: [],
    };
  return crash
    ? { message, cause: t("error.crash_cause"), fix: { text: t("error.crash_fix") }, fields: [] }
    : { message, cause: null, fix: null, fields: [] };
}

/** A fix's dashboard route with `$org`, `$project` and `$env` filled, or null when this page has no such scope. */
export function fixPath(path: string, params: Record<string, string | undefined>): string | null {
  let missing = false;
  const filled = path.replace(/\$(\w+)/g, (_, k: string) => {
    const v = params[k];
    if (!v) missing = true;
    return encodeURIComponent(v ?? "");
  });
  return missing ? null : filled;
}

/** A page below `docs/` as Ket serves it (`/docs/*`: the docs site, else the bundled markdown). */
export const docsPath = (docs: string) => `/docs/${docs.replace(/\.md(?=#|$)/, "")}`;
