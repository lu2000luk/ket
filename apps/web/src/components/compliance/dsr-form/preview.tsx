// The live preview of a data request form (14 §15): the page exactly as the server would send it for the unsaved draft
// (`dsr_forms.preview`), in a frame without scripts. A new version replaces the document in place, so what is chosen
// and scrolled stays and nothing flashes while typing.
import { keepPreviousData } from "@tanstack/react-query";
import { useEffect, useRef, useState } from "react";
import { Choice } from "@/components/data/parts";
import { QueryError } from "@/components/states";
import { Segmented } from "@/components/widgets/look-editor";
import { useOpQuery } from "@/lib/api";
import { type DataRequestForm, type FormParts, type Preview, sendable } from "@/lib/dsr";
import { type MessageKey, t } from "@/lib/i18n";
import { cn } from "@/lib/utils";

const PAGES = [
  "form",
  "sent",
  "code",
  "verify",
  "status",
  "needs_info",
  "download",
  "closed",
] as const;

/** `value` once it has not changed for `ms`. */
export function useSettled<T>(value: T, ms: number): T {
  const [settled, setSettled] = useState(value);
  useEffect(() => {
    const timer = setTimeout(() => setSettled(value), ms);
    return () => clearTimeout(timer);
  }, [value, ms]);
  return settled;
}

export interface PreviewState<T = Preview> {
  /** the last answer that worked */
  data: T | undefined;
  error: unknown;
  page: string;
  setPage: (p: string) => void;
  scheme: string;
  setScheme: (s: string) => void;
  retry: () => void;
}

export function usePreview(
  envId: string,
  form: DataRequestForm,
  patch: Partial<FormParts>,
  locale: string,
): PreviewState {
  const [page, setPage] = useState("form");
  const [scheme, setScheme] = useState(form.theme.scheme === "dark" ? "dark" : "light");
  const draft = useSettled(patch, 300);
  const q = useOpQuery<Preview>(
    "dsr_forms.preview",
    {
      env_id: envId,
      id: form.id,
      locale,
      page,
      scheme,
      ...(Object.keys(draft).length ? { draft: sendable(draft) } : {}),
    },
    { placeholderData: keepPreviousData, retry: false },
  );
  // an error drops the placeholder: the last good page stays under the message
  const [last, setLast] = useState<Preview>();
  if (q.data && q.data !== last) setLast(q.data);
  return {
    data: q.data ?? last,
    error: q.isError ? q.error : null,
    page,
    setPage,
    scheme,
    setScheme,
    retry: () => void q.refetch(),
  };
}

export function FormPreview({
  p,
  pages = PAGES.map((v) => ({ value: v, label: t(`dsrf.p_${v}` as MessageKey) })),
}: {
  p: PreviewState<{ html?: string }>;
  pages?: { value: string; label: string }[];
}) {
  const [width, setWidth] = useState("desktop");
  return (
    <section aria-label={t("dsrf.preview")} className="flex min-w-0 flex-col gap-3">
      <div className="flex min-h-7 flex-wrap items-center gap-2">
        <Choice
          size="sm"
          label={t("dsrf.preview_page")}
          value={p.page}
          options={pages}
          onChange={p.setPage}
        />
        <div className="ms-auto flex flex-wrap items-center gap-2">
          <Segmented
            label={t("widgets.scheme")}
            value={p.scheme}
            options={[
              ["light", t("dsrf.light")],
              ["dark", t("dsrf.dark")],
            ]}
            onChange={p.setScheme}
          />
          <Segmented
            label={t("dsrf.width")}
            value={width}
            options={[
              ["desktop", t("dsrf.desktop")],
              ["phone", t("dsrf.phone")],
            ]}
            onChange={setWidth}
          />
        </div>
      </div>
      {!p.data && p.error ? (
        <QueryError error={p.error} retry={p.retry} className="" />
      ) : (
        <div className="relative h-[calc(100dvh-18rem)] min-h-96 overflow-hidden rounded-xl border bg-muted">
          <div
            className={cn(
              "mx-auto h-full transition-[max-width] spring-gentle",
              width === "phone" ? "max-w-[390px]" : "max-w-[1200px]",
            )}
          >
            <Frame html={p.data?.html} />
          </div>
          {p.error ? (
            <p
              role="status"
              className="absolute inset-x-3 bottom-3 rounded-lg border bg-popover px-3 py-2 text-body"
            >
              {p.error instanceof Error ? p.error.message : t("dsrf.preview_failed")}
            </p>
          ) : null}
        </div>
      )}
    </section>
  );
}

function Frame({ html }: { html: string | undefined }) {
  const ref = useRef<HTMLIFrameElement>(null);
  // the first page is the frame's document; later ones are put into it
  const [first, setFirst] = useState<string>();
  if (html && !first) setFirst(html);
  const [loaded, setLoaded] = useState(false);
  useEffect(() => {
    const doc = ref.current?.contentDocument;
    if (loaded && doc && html) replaceDocument(doc, html);
  }, [loaded, html]);
  return (
    <iframe
      ref={ref}
      title={t("dsrf.preview_frame")}
      sandbox="allow-same-origin"
      srcDoc={first}
      onLoad={() => {
        // links lead nowhere in here
        ref.current?.contentDocument?.addEventListener("click", (e) => {
          if ((e.target as Element).closest?.("a")) e.preventDefault();
        });
        setLoaded(!!first);
      }}
      className="size-full"
    />
  );
}

/** Puts `html` into `doc`, keeping what was chosen or typed (by element id) and the scroll position. */
export function replaceDocument(doc: Document, html: string) {
  const next = new DOMParser().parseFromString(html, "text/html");
  if (next.documentElement.outerHTML === doc.documentElement.outerHTML) return;
  const top = doc.scrollingElement?.scrollTop ?? 0;
  const inputs = "input[id], select[id], textarea[id]";
  const kept = new Map(
    [...doc.querySelectorAll<HTMLInputElement>(inputs)].map((e) => [e.id, e] as const),
  );
  doc.replaceChild(doc.adoptNode(next.documentElement), doc.documentElement);
  for (const e of doc.querySelectorAll<HTMLInputElement>(inputs)) {
    const old = kept.get(e.id);
    if (!old || old.type !== e.type || e.type === "file") continue;
    if (e.type === "radio" || e.type === "checkbox") e.checked = old.checked;
    else if (
      e.tagName !== "SELECT" ||
      [...e.querySelectorAll("option")].some((o) => o.value === old.value)
    )
      e.value = old.value;
  }
  if (doc.scrollingElement) doc.scrollingElement.scrollTop = top;
}
