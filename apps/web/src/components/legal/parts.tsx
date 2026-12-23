// Shared parts of the legal pages (22 §27): who may do what here, the status badges, the frames a document is read in,
// and the pickers of a counterparty and a template.
import { ArrowRight } from "lucide-react";
import { useEffect, useMemo, useState } from "react";
import { UnifiedDiff } from "@/components/agent/parts";
import { useInstalls } from "@/components/compliance/dsr-form/settings-panels";
import { Choice } from "@/components/data/parts";
import { useMembers } from "@/components/feedback/parts";
import { useScope } from "@/components/scripts/parts";
import { EmptyState } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Picker } from "@/components/ui/picker";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { useOpAll } from "@/lib/data";
import { type MessageKey, t } from "@/lib/i18n";
import {
  DOC_TONE,
  ENVELOPE_TONE,
  type FactChange,
  fromBase64,
  type LegalSettings,
  type LegalTemplate,
  lg,
  openFile,
  type Party,
  paper,
  unified,
} from "@/lib/legal";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";
import { useDebounced } from "@/lib/use-debounced";
import { cn } from "@/lib/utils";

/** The project of the page, what this member may do with its legal documents, and the address of the pages. */
export function useLegal() {
  const { me, org, project, env } = useScope();
  return {
    me,
    org,
    project,
    env,
    pid: project.id,
    base: `/${org.slug}/${project.slug}/${env.slug}/compliance/legal`,
    params: { org: org.slug, project: project.slug, env: env.slug },
    canRead: can(project, "legal:read"),
    canWrite: can(project, "legal:write"),
    canAdmin: can(project, "legal:admin"),
    canDelete: can(project, "legal:delete"),
  };
}

export const useLegalSettings = () => {
  const { pid, canRead } = useLegal();
  return useOpQuery<LegalSettings>(
    "legal_settings.get",
    { project_id: pid },
    { enabled: canRead, staleTime: 60_000 },
  );
};

/** Who can collect signatures: Ket itself and the installed e-signature services, by id. */
export function useProviders() {
  const { org, project } = useLegal();
  const installs = useInstalls(org.id, project.id, { capability: "esign" });
  const name = (id: string) =>
    id === "ket" ? "Ket" : (installs.list.find((i) => i.id === id)?.name ?? id);
  /** `kept`: the one in use, listed even when it is gone */
  const options = (kept: string) =>
    [...new Set(["ket", ...installs.list.map((i) => i.id ?? ""), kept])]
      .filter(Boolean)
      .map((value) => ({ value, label: name(value) }));
  return { installs, name, options };
}

export const DocStatus = ({ status }: { status: string }) => (
  <StatusBadge status={status} tone={DOC_TONE[status] ?? "neutral"} label={lg("st", status)} />
);
export const EnvelopeStatus = ({ status }: { status: string }) => (
  <StatusBadge
    status={status}
    tone={ENVELOPE_TONE[status] ?? "neutral"}
    label={lg("est", status)}
  />
);

/** The name of a member, the id of one who left. */
export function MemberName({ id }: { id: string | null | undefined }) {
  const { org } = useLegal();
  const members = useMembers(org.id);
  if (!id) return <span className="text-muted-foreground">—</span>;
  const m = members.get(id);
  return <span className="truncate">{m ? m.name || m.email : id}</span>;
}

/** Opens or saves the file of an Op that answers `{url | data, filename}`. */
export function useFile(op: "legal_documents.download" | "legal_envelopes.download") {
  const m = useOpMutation<Parameters<typeof openFile>[0]>(op, {
    onSuccess: openFile,
    onError: (e) => toast.error(e),
  });
  return m;
}

/** A document's text on white paper, in a frame that runs nothing. */
export function DocumentFrame({
  html,
  title,
  lang,
  className,
}: {
  html: string;
  title: string;
  lang?: string | null;
  className?: string;
}) {
  return (
    <iframe
      title={title}
      sandbox=""
      srcDoc={paper(html, lang)}
      className={cn(
        "h-[calc(100dvh-16rem)] min-h-96 w-full rounded-xl border bg-white [color-scheme:light]",
        className,
      )}
    />
  );
}

/** The address of `data` (base64) as a file of this page, for as long as it is shown. */
function useBlobUrl(data: string | null | undefined): string | undefined {
  const [url, setUrl] = useState<string>();
  useEffect(() => {
    if (!data) return setUrl(undefined);
    const next = URL.createObjectURL(new Blob([fromBase64(data)], { type: "application/pdf" }));
    setUrl(next);
    return () => URL.revokeObjectURL(next);
  }, [data]);
  return url;
}

/** A PDF in the browser's own viewer; the plain link where it has none. */
export function PdfFrame({
  data,
  title,
  className,
}: {
  data: string | null | undefined;
  title: string;
  className?: string;
}) {
  const url = useBlobUrl(data);
  const shape = cn("h-[calc(100dvh-16rem)] min-h-96 w-full rounded-xl border bg-muted", className);
  if (!url) return <div className={shape} />;
  if (!navigator.pdfViewerEnabled)
    return (
      <div className={cn(shape, "flex items-center justify-center p-6 text-center text-body")}>
        <a href={url} target="_blank" rel="noreferrer" className="underline underline-offset-2">
          {t("lg.open_pdf")}
        </a>
      </div>
    );
  return <iframe title={title} src={`${url}#view=FitH&navpanes=0`} className={shape} />;
}

/** What changed between two stored texts. */
export function Diff({
  hunks,
  added,
  deleted,
  className,
}: {
  hunks: Parameters<typeof unified>[0];
  added: number;
  deleted: number;
  className?: string;
}) {
  if (hunks.length === 0)
    return <p className="py-6 text-center text-body text-muted-foreground">{t("lg.same_text")}</p>;
  return (
    <div className="flex min-w-0 flex-col gap-2">
      <p className="text-meta tabular-nums">
        <span className="text-success-foreground">+{added}</span>{" "}
        <span className="text-destructive-foreground">−{deleted}</span>
      </p>
      <UnifiedDiff diff={unified(hunks)} className={cn("max-h-[60dvh]", className)} />
    </div>
  );
}

const SIGN = { added: "+", removed: "−", changed: "~" } as const;

/** Facts of the install that differ, grouped by what they are about. */
export function FactChanges({ changes }: { changes: FactChange[] }) {
  const groups = new Map<string, FactChange[]>();
  for (const c of changes) groups.set(c.section, [...(groups.get(c.section) ?? []), c]);
  return (
    <dl className="flex flex-col gap-3 text-body">
      {[...groups].map(([section, items]) => (
        <div key={section} className="flex min-w-0 flex-col gap-1">
          <dt className="text-meta text-muted-foreground">{lg("sec", section)}</dt>
          {items.map((c) => (
            <dd key={c.item} className="flex min-w-0 items-baseline gap-2">
              <span
                aria-hidden
                className={cn(
                  "w-3 shrink-0 text-center font-mono text-mono",
                  c.change === "added" && "text-success-foreground",
                  c.change === "removed" && "text-destructive-foreground",
                  c.change === "changed" && "text-warning-foreground",
                )}
              >
                {SIGN[c.change]}
              </span>
              <span className="sr-only">{t(`lg.change_${c.change}` as MessageKey)}</span>
              <span className="min-w-0 break-words">{factName(c)}</span>
            </dd>
          ))}
        </div>
      ))}
    </dl>
  );
}

/** The name in the fact itself, else its key without the host and category Ket puts around it. */
function factName(c: FactChange): string {
  const v = (c.after ?? c.before) as { name?: unknown } | null;
  if (typeof v?.name === "string") return v.name;
  return c.item.replace(/^[a-z_]+: /, "").replace(/_/g, " ");
}

/** Counterparties by name; what is typed is also looked up on the server when there are more than one page. */
export function PartyPicker({
  value,
  onChange,
  disabled,
  placeholder = t("lg.choose_party"),
  none,
}: {
  value: string | null;
  onChange: (id: string | null) => void;
  disabled?: boolean;
  placeholder?: string;
  /** the label of "no counterparty", when that is a choice */
  none?: string;
}) {
  const { pid } = useLegal();
  const q = useOpAll<{ parties: Party[] }>("legal_parties.list", { project_id: pid, limit: 200 });
  const options = (q.data?.parties ?? []).map((p) => ({
    value: p.id,
    label: p.legal_name,
    hint: p.country ?? undefined,
  }));
  return (
    <Picker
      label={t("lg.party")}
      placeholder={placeholder}
      disabled={disabled}
      options={none ? [{ value: "", label: none }, ...options] : options}
      value={value ?? (none ? "" : null)}
      onChange={(v) => onChange(v || null)}
    />
  );
}

export function useTemplates(filter: { audience?: string } = {}) {
  const { pid, canRead } = useLegal();
  return useOpAll<{ templates: LegalTemplate[] }>(
    "legal_templates.list",
    { project_id: pid, limit: 200, ...filter },
    { enabled: canRead },
  );
}

export function useSearch(): {
  text: string;
  setText: (v: string) => void;
  /** what to ask the server for, once typing stops */
  q: string | undefined;
} {
  const [text, setText] = useState("");
  const settled = useDebounced(text.trim(), 250);
  return useMemo(() => ({ text, setText, q: settled || undefined }), [text, settled]);
}

export const linkClass =
  "rounded-sm outline-none hover:underline focus-visible:ring-2 focus-visible:ring-ring";

/** A search box of a list's toolbar. */
export function Find({
  label,
  value,
  onChange,
}: {
  label: string;
  value: string;
  onChange: (v: string) => void;
}) {
  return (
    <Input
      type="search"
      className="w-56"
      aria-label={label}
      placeholder={label}
      value={value}
      onChange={(e) => onChange(e.target.value)}
    />
  );
}

/** "Nothing matches" of a filtered list. */
export const NoMatch = ({ onClear }: { onClear: () => void }) => (
  <EmptyState
    variant="no-results"
    title={t("lg.no_match")}
    action={
      <Button variant="outline" onClick={onClear}>
        {t("filter.clear_all")}
      </Button>
    }
  />
);

/** Two stored versions to compare, newest first. */
export function VersionPair({
  versions,
  from,
  to,
  onChange,
}: {
  versions: number[];
  from: number;
  to: number;
  onChange: (pair: { from: number; to: number }) => void;
}) {
  const options = versions.map((v) => ({ value: String(v), label: t("lg.version_n", { n: v }) }));
  return (
    <div className="flex items-center gap-2">
      <Choice
        size="sm"
        label={t("lg.compare_from")}
        value={String(from)}
        options={options}
        onChange={(v) => onChange({ from: Number(v), to })}
      />
      <ArrowRight aria-hidden className="size-3.5 text-muted-foreground" />
      <Choice
        size="sm"
        label={t("lg.compare_to")}
        value={String(to)}
        options={options}
        onChange={(v) => onChange({ from, to: Number(v) })}
      />
    </div>
  );
}
