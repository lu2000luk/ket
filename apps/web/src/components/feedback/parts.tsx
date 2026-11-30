// Building blocks of the feedback pages (06 §3, 08 §2.5 Feedback): sentiment and status badges, the member and
// sentiment-option lookups, a compact feedback list (crash and user pages) and the sentiment option editor shared
// by the widget studio and the survey builder's per-question override.
import { useInfiniteQuery } from "@tanstack/react-query";
import { Link, useNavigate } from "@tanstack/react-router";
import { GripVertical, ImageIcon, Plus, X } from "lucide-react";
import { useState } from "react";
import { LoadMore } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { Ago } from "@/components/detail";
import type { PageTab } from "@/components/page";
import { QueryError } from "@/components/states";
import { StatusBadge as SharedStatusBadge, toneFromVariant } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Slider } from "@/components/ui/slider";
import { Tip } from "@/components/ui/tooltip";
import { IconPicker } from "@/components/widgets/icon-picker";
import { useReorder } from "@/components/widgets/reorder";
import { type OpInput, useApi, useOpQuery } from "@/lib/api";
import {
  type FeedbackItem,
  type FeedbackPage,
  type FeedbackSettings,
  type Member,
  type OptionError,
  type SentimentOption,
  scoreVariant,
  statusVariant,
  validateOptions,
} from "@/lib/feedback";
import { type MessageKey, t } from "@/lib/i18n";
import { cn } from "@/lib/utils";
import { valueFromLabel } from "@/lib/widgets";

/** The Feedback page's tabs (DESIGN.md: a sub-page is a tab of its parent, never a nested sidebar row). */
export const feedbackTabs = (base: string): PageTab[] => [
  { label: t("fb.tab_inbox"), href: `${base}/feedback`, exact: true },
  { label: t("nav.feedback_clusters"), href: `${base}/feedback/clusters` },
];

export function StatusBadge({ status }: { status: string }) {
  return (
    <SharedStatusBadge
      status={status}
      tone={toneFromVariant(statusVariant(status))}
      label={t(`fb.status_${status}` as MessageKey) ?? status}
    />
  );
}

/** The frozen sentiment, else the rating, else the AI's sentiment marked as such. */
export function SentimentBadge({ f }: { f: FeedbackItem }) {
  if (f.sentiment)
    return (
      <SharedStatusBadge
        tone={toneFromVariant(scoreVariant(f.sentiment.score))}
        label={f.sentiment.label}
      />
    );
  if (f.rating != null)
    return (
      <span className="text-body tabular-nums">
        {f.rating_scale ? `${f.rating}/${f.rating_scale}` : String(f.rating)}
      </span>
    );
  if (f.estimated_score != null)
    return (
      <Tip label={t("fb.estimated_help")}>
        <span className="text-meta text-muted-foreground">
          {t("fb.estimated", { score: f.estimated_score.toFixed(2) })}
        </span>
      </Tip>
    );
  if (f.ai?.sentiment_value)
    return (
      <Tip label={t("fb.ai_sentiment_help")}>
        <span className="text-meta text-muted-foreground">
          {t("fb.ai_value", { value: f.ai.sentiment_value })}
        </span>
      </Tip>
    );
  return <span className="text-muted-foreground">—</span>;
}

/** The org's members by id; empty when the member may not list them (assignees then show as ids). */
export function useMembers(orgId: string): Map<string, Member> {
  const q = useOpQuery<{ members: Member[] }>(
    "members.list",
    { org_id: orgId, limit: 200 },
    { retry: false, staleTime: 5 * 60_000 },
  );
  return new Map((q.data?.members ?? []).map((m) => [m.id, m]));
}

/** The env's effective feedback settings (sentiment options, kinds, ai_triage). */
export function useFeedbackSettings(projectId: string, envId?: string) {
  return useOpQuery<FeedbackSettings>("feedback_settings.get", {
    project_id: projectId,
    ...(envId ? { env_id: envId } : {}),
  });
}

/** A compact, paged feedback list for another page's section (a crash's or a user's feedback). */
export function FeedbackList({
  input,
  linkParams,
  label,
}: {
  input: OpInput;
  linkParams: { org: string; project: string; env: string };
  label: string;
}) {
  const api = useApi();
  const navigate = useNavigate();
  const q = useInfiniteQuery({
    queryKey: ["feedback.list", { ...input, limit: 50 }],
    queryFn: ({ pageParam, signal }) =>
      api.op<FeedbackPage>("feedback.list", { ...input, limit: 50, after: pageParam }, { signal }),
    initialPageParam: undefined as string | undefined,
    getNextPageParam: (last) => last.next ?? undefined,
  });
  if (q.isError && !q.data)
    return <QueryError error={q.error} retry={() => q.refetch()} className="" />;
  const columns: Column<FeedbackItem>[] = [
    {
      id: "message",
      header: t("fb.message"),
      title: (f) => f.message ?? undefined,
      cell: (f) => (
        <Link
          to="/$org/$project/$env/feedback/$feedbackId"
          params={{ ...linkParams, feedbackId: f.id }}
          className="outline-none hover:underline focus-visible:underline"
        >
          {f.message || t("fb.no_message")}
        </Link>
      ),
    },
    { id: "status", header: t("fb.status"), cell: (f) => <StatusBadge status={f.status} /> },
    { id: "sentiment", header: t("fb.sentiment"), cell: (f) => <SentimentBadge f={f} /> },
    {
      id: "time",
      header: t("fb.time"),
      className: "whitespace-nowrap",
      cell: (f) => <Ago iso={f.inserted_at} />,
    },
  ];
  return (
    <DataGrid
      label={label}
      columns={columns}
      rows={q.data?.pages.flatMap((p) => p.feedback)}
      rowKey={(f) => f.id}
      loading={q.isPending}
      controls={false}
      onOpen={(f) =>
        void navigate({
          to: "/$org/$project/$env/feedback/$feedbackId",
          params: { ...linkParams, feedbackId: f.id },
        })
      }
      empty={
        <p className="px-3 py-6 text-center text-body text-muted-foreground">{t("fb.none")}</p>
      }
      footer={<LoadMore q={q} />}
    />
  );
}

export function ScreenshotMark({ f }: { f: FeedbackItem }) {
  if (!f.has_screenshot) return null;
  return (
    <ImageIcon
      className="size-4 text-muted-foreground"
      role="img"
      aria-label={t("fb.has_screenshot")}
    />
  );
}

// --- sentiment option editor (06 §3.6) ---------------------------------------------------------------------------

const ERRORS: Record<OptionError, MessageKey> = {
  count: "fb.opt_err_count",
  value: "fb.opt_err_value",
  value_dup: "fb.opt_err_value_dup",
  label: "fb.opt_err_label",
  icon: "fb.opt_err_icon",
  score: "fb.opt_err_score",
  score_dup: "fb.opt_err_score_dup",
};

/** The next free `option_n` value and a score not used yet (halfway into the widest gap). */
function blankOption(opts: SentimentOption[]): SentimentOption {
  const values = new Set(opts.map((o) => o.value));
  let n = opts.length + 1;
  while (values.has(`option_${n}`)) n++;
  const scores = [...opts.map((o) => o.score), 0, 1].sort((a, b) => a - b);
  let best = 0.5;
  let gap = -1;
  for (let i = 1; i < scores.length; i++)
    if (scores[i] - scores[i - 1] > gap) {
      gap = scores[i] - scores[i - 1];
      best = Number(((scores[i] + scores[i - 1]) / 2).toFixed(3));
    }
  if (opts.some((o) => o.score === best)) best = opts.some((o) => o.score === 1) ? 0 : 1;
  return { value: `option_${n}`, label: "", icon: null, score: best };
}

/**
 * The sentiment option list (06 §3.6): one row per option, a drag handle (arrow keys move it), an icon picker, the
 * label, its value in mono under it and a 0–1 score slider. A new option's value follows its label until edited
 * (opinionated forms: derive instead of asking); a stored option keeps its value, so stored feedback keeps meaning.
 */
export function OptionsEditor({
  value,
  onChange,
  disabled,
  label,
}: {
  value: SentimentOption[];
  onChange: (next: SentimentOption[]) => void;
  disabled?: boolean;
  label: string;
}) {
  // values present when the editor opened: stored somewhere, so they are never re-derived
  const [saved] = useState(() => new Set(value.map((o) => o.value)));
  const [editing, setEditing] = useState<Set<number>>(() => new Set());
  const reorder = useReorder(value, onChange);
  const problems = validateOptions(value);
  const rowErrors = (row: number) => problems.filter((p) => p.row === row);
  const set = (i: number, patch: Partial<SentimentOption>) =>
    onChange(value.map((o, j) => (j === i ? { ...o, ...patch } : o)));
  const derived = (o: SentimentOption) =>
    !saved.has(o.value) && (/^option_\d+$/.test(o.value) || o.value === valueFromLabel(o.label));
  const listError = rowErrors(-1)[0];
  const removedSaved = [...saved].some((v) => !value.some((o) => o.value === v));
  return (
    <fieldset aria-label={label} className="flex min-w-0 flex-col gap-2" disabled={disabled}>
      <ol className="flex flex-col" data-reorder="">
        {value.map((o, i) => {
          const errs = rowErrors(i);
          const n = i + 1;
          const valueBad = errs.some((e) => e.error.startsWith("value"));
          const showValueInput = editing.has(i) || valueBad;
          return (
            <li
              // biome-ignore lint/suspicious/noArrayIndexKey: rows are positional; a label edit must keep focus
              key={i}
              {...reorder.item(i)}
              className="group flex flex-col gap-1.5 rounded-lg border-transparent border-t-2 py-2 data-dragging:opacity-50 data-over:border-t-brand"
            >
              <div className="flex min-w-0 items-center gap-2">
                {!disabled && (
                  <button
                    type="button"
                    {...reorder.handle(i)}
                    aria-label={t("widgets.move_option", { n })}
                    className="-ms-1 flex h-8 w-5 shrink-0 cursor-grab items-center justify-center rounded-sm text-muted-foreground outline-none hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring active:cursor-grabbing"
                  >
                    <GripVertical className="size-4" aria-hidden />
                  </button>
                )}
                <IconPicker
                  label={t("fb.opt_icon_n", { n })}
                  value={o.icon}
                  disabled={disabled}
                  onChange={(icon) => set(i, { icon })}
                />
                <Input
                  aria-label={t("fb.opt_label_n", { n })}
                  className="min-w-0 flex-1"
                  value={o.label}
                  maxLength={40}
                  placeholder={t("widgets.option_label")}
                  aria-invalid={errs.some((e) => e.error === "label") || undefined}
                  onChange={(e) => {
                    const l = e.target.value;
                    set(
                      i,
                      derived(o) ? { label: l, value: valueFromLabel(l) || o.value } : { label: l },
                    );
                  }}
                />
                {!disabled && (
                  <Button
                    size="icon-sm"
                    variant="ghost"
                    aria-label={t("fb.opt_remove", { n })}
                    disabled={value.length <= 2}
                    className="opacity-0 group-focus-within:opacity-100 group-hover:opacity-100 disabled:hidden"
                    onClick={() => onChange(value.filter((_, j) => j !== i))}
                  >
                    <X aria-hidden />
                  </Button>
                )}
              </div>
              <div className={cn("flex min-w-0 items-center gap-3", !disabled && "ps-7")}>
                <div className="flex min-w-0 flex-1 items-center">
                  {showValueInput ? (
                    <Input
                      aria-label={t("fb.opt_value_n", { n })}
                      size="sm"
                      className="h-7 font-mono"
                      value={o.value}
                      maxLength={32}
                      spellCheck={false}
                      aria-invalid={valueBad || undefined}
                      onChange={(e) => set(i, { value: e.target.value })}
                    />
                  ) : (
                    <Tip label={t("widgets.value_tip")}>
                      <button
                        type="button"
                        className="max-w-full truncate rounded-sm font-mono text-muted-foreground text-xs outline-none hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring"
                        aria-label={t("widgets.edit_value", { n, value: o.value })}
                        onClick={() => setEditing((s) => new Set(s).add(i))}
                      >
                        {o.value}
                      </button>
                    </Tip>
                  )}
                </div>
                <div className="flex w-40 shrink-0 items-center gap-2">
                  {/* in hundredths: a float step would fail the form's native step check */}
                  <Slider
                    min={0}
                    max={100}
                    step={5}
                    value={Number.isFinite(o.score) ? Math.round(o.score * 100) : 0}
                    disabled={disabled}
                    getAriaLabel={() => t("fb.opt_score_n", { n })}
                    onValueChange={(v) => set(i, { score: (Array.isArray(v) ? v[0] : v) / 100 })}
                    className="min-w-0 flex-1 [&_[data-slot=slider-control]]:min-w-0"
                  />
                  <span className="w-8 text-end text-meta text-muted-foreground tabular-nums">
                    {Number.isFinite(o.score) ? o.score.toFixed(2) : "?"}
                  </span>
                </div>
              </div>
              {errs.map((e) => (
                <p
                  key={e.error}
                  role="alert"
                  className={cn("text-destructive-foreground text-xs", !disabled && "ps-7")}
                >
                  {t(ERRORS[e.error])}
                </p>
              ))}
            </li>
          );
        })}
      </ol>
      {reorder.status}
      {listError && (
        <p role="alert" className="text-destructive-foreground text-xs">
          {t(ERRORS[listError.error])}
        </p>
      )}
      {removedSaved && <p className="text-meta text-muted-foreground">{t("fb.history_note")}</p>}
      {!disabled && value.length < 10 && (
        <div>
          <Button
            size="sm"
            variant="ghost"
            onClick={() => onChange([...value, blankOption(value)])}
          >
            <Plus aria-hidden />
            {t("fb.opt_add")}
          </Button>
        </div>
      )}
    </fieldset>
  );
}
