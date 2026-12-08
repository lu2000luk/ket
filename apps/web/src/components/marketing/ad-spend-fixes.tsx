// Ad spend fixes (22 §10.6, #544): the typed fixes of `ad_spend.diagnose` and `ad_spend.audit`. A safe fix is an Op
// call with its inverse: applied in one click with an Undo toast, or in a batch ("Review N safe changes"). An unsafe
// fix opens the page that does it.
import { useQueryClient } from "@tanstack/react-query";
import { Link } from "@tanstack/react-router";
import { ArrowRight } from "lucide-react";
import { useState } from "react";
import { platformName } from "@/components/marketing/ad-spend";
import { useScope } from "@/components/marketing/shared";
import { Button } from "@/components/ui/button";
import {
  Sheet,
  SheetBody,
  SheetFooter,
  SheetHeader,
  SheetPopup,
  SheetTitle,
} from "@/components/ui/sheet";
import { type OpInput, type OpName, useApi } from "@/lib/api";
import { type MessageKey, t } from "@/lib/i18n";
import { toast } from "@/lib/toast";

export interface FixDiff {
  path: string;
  before: unknown;
  after: unknown;
}

export interface Fix {
  id: string;
  kind: string;
  safe: boolean;
  title: string;
  op: string | null;
  input: Record<string, unknown> | null;
  preview: FixDiff[];
  undo: { op: string; input: Record<string, unknown>; from_result: string[] } | null;
  page: "sources" | "integrations" | null;
  params: Record<string, unknown> | null;
}

export interface ReadinessItem {
  key: "spend_connected" | "goal" | "revenue_goal" | "customer_goal" | "coverage" | "versions";
  ok: boolean;
  detail: Record<string, unknown> | null;
  fixes: Fix[];
}

export interface SourceHealth {
  id: string;
  name: string;
  kind: string;
  platform: string | null;
  enabled: boolean;
  status: string;
  last_error: string | null;
  freshness_hours: number;
  stale: boolean;
  api_version: string | null;
  sunset: string | null;
  sunsetting: boolean;
}

export interface Diagnosis {
  ready: number;
  total: number;
  readiness: ReadinessItem[];
  sources: SourceHealth[];
  coverage: { value: number | null; target: number; platforms: PlatformCoverage[] };
  issues: Record<string, number>;
  detected: { platform: string; sessions: number; click_sessions: number; kind: string }[];
  fixes: Fix[];
  currency: string;
  analytics_error: string | null;
}

export interface PlatformCoverage {
  platform: string;
  spend: number;
  mapped: number;
  coverage: number | null;
}

/** The label of a fix: the common kinds read from their input, the rest use the server's title. */
export function fixTitle(f: Fix): string {
  const i = f.input ?? {};
  const p = f.params ?? {};
  switch (f.kind) {
    case "add_source_alias": {
      const d = f.preview[0];
      const added = Array.isArray(d?.after) ? String(d.after[d.after.length - 1]) : "";
      return t("as.fix_alias", { value: added, platform: platformName(d?.path.split(".")[1]) });
    }
    case "add_campaign_map":
      return t("as.fix_map", {
        spend: String(i.campaign_id ?? i.campaign_pattern ?? platformName(String(i.platform))),
        touch: String(i.utm_campaign ?? i.utm_id ?? i.utm_source ?? ""),
      });
    case "connect_source":
      return p.platform
        ? t("as.fix_connect_platform", { platform: platformName(String(p.platform)) })
        : t("as.fix_connect");
    default:
      return f.title;
  }
}

/** `key` with the count `n`; `<key>_one` when n is 1. */
export const tn = (key: MessageKey, n: number) =>
  t((n === 1 ? `${key}_one` : key) as MessageKey, { n });

const short = (v: unknown): string => {
  if (v == null) return "—";
  if (typeof v === "string") return v;
  if (Array.isArray(v)) return v.map(short).join(", ");
  if (typeof v === "object") {
    const o = v as Record<string, unknown>;
    // a goal reads as its name with its flags
    if ("event" in o || "table" in o || "kind" in o) {
      const flags = [
        o.revenue === true && t("as.flag_revenue"),
        o.customer === true && t("as.flag_customer"),
      ]
        .filter(Boolean)
        .join(", ");
      return `${String(o.name ?? o.key ?? o.event)}${flags ? ` (${flags})` : ""}`;
    }
    return Object.entries(o)
      .filter(([, x]) => x != null && x !== "")
      .map(([k, x]) => `${k}: ${short(x)}`)
      .join(" · ");
  }
  return String(v);
};

/** A diff path in user words (the raw path stays in the tooltip). */
function pathLabel(path: string): string {
  const [head, ...rest] = path.split(".");
  if (head === "ad_campaign_maps") return t("as.diff_map");
  if (head === "goals") return t("as.diff_goals");
  if (head === "source_aliases") return t("as.diff_aliases", { platform: platformName(rest[0]) });
  if (head === "sources" && rest.at(-1) === "api_version")
    return t("as.diff_version", { name: rest.slice(0, -1).join(".") });
  if (head === "sources") return rest.join(".");
  return path;
}

const PathLabel = ({ path }: { path: string }) => (
  <span className="text-muted-foreground" title={path}>
    {pathLabel(path)}
  </span>
);

/** One preview line: string lists show what is added and removed, the rest before → after. */
function DiffLine({ d }: { d: FixDiff }) {
  const strings = (x: unknown) => Array.isArray(x) && x.every((y) => typeof y === "string");
  if (strings(d.before) && strings(d.after)) {
    const before = d.before as string[];
    const after = d.after as string[];
    const added = after.filter((x) => !before.includes(x));
    const removed = before.filter((x) => !after.includes(x));
    return (
      <span className="flex min-w-0 flex-wrap items-center gap-x-2 gap-y-0.5">
        <PathLabel path={d.path} />
        {added.map((x) => (
          <span key={`+${x}`} className="font-mono text-mono text-success-foreground">
            + {x}
          </span>
        ))}
        {removed.map((x) => (
          <span key={`-${x}`} className="font-mono text-destructive-foreground text-mono">
            − {x}
          </span>
        ))}
      </span>
    );
  }
  return (
    <span className="flex min-w-0 flex-wrap items-center gap-x-2 gap-y-0.5">
      <PathLabel path={d.path} />
      {d.before != null && (
        <span className="min-w-0 break-words line-through">{short(d.before)}</span>
      )}
      {d.before != null && (
        <ArrowRight aria-hidden className="size-3 shrink-0 text-muted-foreground" />
      )}
      <span className="min-w-0 break-words">{short(d.after)}</span>
    </span>
  );
}

export function FixPreview({ fix }: { fix: Fix }) {
  if (fix.preview.length === 0) return null;
  return (
    <ul className="flex min-w-0 flex-col gap-1 text-meta" aria-label={t("as.fix_changes")}>
      {fix.preview.map((d) => (
        <li key={d.path} className="min-w-0">
          <DiffLine d={d} />
        </li>
      ))}
    </ul>
  );
}

const pick = (out: unknown, keys: string[]) =>
  Object.fromEntries(keys.map((k) => [k, (out as Record<string, unknown> | null)?.[k]]));

/** Applies fixes through their Ops; each success offers Undo (the inverse Op) in a toast. */
export function useApplyFix() {
  const api = useApi();
  const qc = useQueryClient();
  const [pending, setPending] = useState<string | null>(null);
  // everything the fixes touch is an ad spend resource: settings, maps, sources and the reports built on them
  const refresh = () =>
    qc.invalidateQueries({ predicate: (q) => /^ad_/.test(String(q.queryKey[0])) });
  const run = async (f: Fix) => {
    const out = await api.op(f.op as OpName, f.input as OpInput);
    return { f, out };
  };
  const undoAll = async (done: { f: Fix; out: unknown }[]) => {
    try {
      for (const { f, out } of [...done].reverse())
        if (f.undo)
          await api.op(
            f.undo.op as OpName,
            {
              ...f.undo.input,
              ...pick(out, f.undo.from_result),
            } as OpInput,
          );
      toast.success(t("as.fix_undone"));
    } catch (e) {
      toast.error(e);
    }
    void refresh();
  };
  const finish = (done: { f: Fix; out: unknown }[], title: string) => {
    void refresh();
    if (done.some((d) => d.f.undo)) toast.undo(title, () => undoAll(done));
    else toast.success(title);
  };
  return {
    pending,
    apply: async (f: Fix) => {
      if (!f.op) return;
      setPending(f.id);
      try {
        finish([await run(f)], fixTitle(f));
      } catch (e) {
        toast.error(e);
      } finally {
        setPending(null);
      }
    },
    /** In sequence; stops at the first error and still offers Undo of what was applied. */
    applyAll: async (fixes: Fix[]) => {
      setPending("batch");
      const done: { f: Fix; out: unknown }[] = [];
      try {
        for (const f of fixes) done.push(await run(f));
        finish(done, tn("as.fix_applied_n", done.length));
        return true;
      } catch (e) {
        toast.error(e);
        if (done.length) finish(done, tn("as.fix_applied_n", done.length));
        return false;
      } finally {
        setPending(null);
      }
    },
  };
}

/** The page an unsafe fix opens. */
export function useFixHref() {
  const { org, project, env } = useScope();
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  return (f: Fix) =>
    f.page === "integrations"
      ? `${base}/settings/integrations${f.params?.integration_id ? `/${f.params.integration_id}` : ""}`
      : `${base}/attribution/spend/sources`;
}

/** One fix: its title, its diff and Apply (safe) or a link to the page that does it. */
export function FixRow({
  fix,
  write,
  applier,
}: {
  fix: Fix;
  write: boolean;
  applier: ReturnType<typeof useApplyFix>;
}) {
  const href = useFixHref();
  return (
    <div className="flex min-w-0 items-start justify-between gap-3">
      <div className="flex min-w-0 flex-col gap-1">
        <span className="min-w-0 break-words text-body">{fixTitle(fix)}</span>
        <FixPreview fix={fix} />
      </div>
      {fix.op ? (
        write && (
          <Button
            size="xs"
            variant="outline"
            className="shrink-0"
            disabled={applier.pending !== null}
            onClick={() => void applier.apply(fix)}
          >
            {t("as.fix_apply")}
          </Button>
        )
      ) : (
        <Button
          size="xs"
          variant="outline"
          className="shrink-0"
          render={<Link to={href(fix) as "/"} />}
        >
          {t("as.fix_open")}
        </Button>
      )}
    </div>
  );
}

/** "Review N safe changes": the batch with each diff, applied in sequence with one Undo. */
export function SafeBatch({
  fixes,
  write,
  applier,
}: {
  fixes: Fix[];
  write: boolean;
  applier: ReturnType<typeof useApplyFix>;
}) {
  const [open, setOpen] = useState(false);
  const safe = fixes.filter((f) => f.safe && f.op);
  if (!write || safe.length === 0) return null;
  return (
    <>
      <Button size="sm" variant="outline" onClick={() => setOpen(true)}>
        {tn("as.review_safe", safe.length)}
      </Button>
      <Sheet open={open} onOpenChange={setOpen}>
        <SheetPopup className="[--sheet-w:35rem]">
          <SheetHeader>
            <SheetTitle>{tn("as.review_safe", safe.length)}</SheetTitle>
          </SheetHeader>
          <SheetBody>
            <ol className="flex flex-col divide-y">
              {safe.map((f) => (
                <li key={f.id} className="flex min-w-0 flex-col gap-1 py-3 first:pt-0">
                  <span className="min-w-0 break-words text-body">{fixTitle(f)}</span>
                  <FixPreview fix={f} />
                </li>
              ))}
            </ol>
          </SheetBody>
          <SheetFooter>
            <Button variant="ghost" onClick={() => setOpen(false)}>
              {t("as.cancel")}
            </Button>
            <Button
              disabled={applier.pending !== null}
              onClick={async () => {
                if (await applier.applyAll(safe)) setOpen(false);
              }}
            >
              {tn("as.apply_n", safe.length)}
            </Button>
          </SheetFooter>
        </SheetPopup>
      </Sheet>
    </>
  );
}
