// Building blocks of the feedback pages (06 §3, 08 §2.5 Feedback): sentiment and status badges, the member and
// sentiment-option lookups, a compact feedback list (crash and user pages) and the sentiment option editor shared
// by /settings/feedback and the survey builder's per-question override.
import { useInfiniteQuery } from "@tanstack/react-query";
import { Link, useNavigate } from "@tanstack/react-router";
import { ArrowDown, ArrowUp, ImageIcon, Plus, ThumbsDown, ThumbsUp, Trash2 } from "lucide-react";
import { useId } from "react";
import { LoadMore } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { Ago } from "@/components/detail";
import type { PageTab } from "@/components/page";
import { QueryError } from "@/components/states";
import { StatusBadge as SharedStatusBadge, toneFromVariant } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Tip } from "@/components/ui/tooltip";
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
  thumbs,
  validateOptions,
} from "@/lib/feedback";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";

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
  const id = useId();
  const problems = validateOptions(value);
  const rowErrors = (row: number) => problems.filter((p) => p.row === row);
  const set = (i: number, patch: Partial<SentimentOption>) =>
    onChange(value.map((o, j) => (j === i ? { ...o, ...patch } : o)));
  const move = (i: number, by: number) => {
    const next = [...value];
    const [o] = next.splice(i, 1);
    next.splice(i + by, 0, o);
    onChange(next);
  };
  const listError = rowErrors(-1)[0];
  return (
    <div className="flex flex-col gap-3">
      <fieldset aria-label={label} className="flex flex-col gap-2" disabled={disabled}>
        <div className="hidden grid-cols-[1fr_1.4fr_6rem_6rem_auto] gap-2 px-1 text-muted-foreground text-xs sm:grid">
          <span id={`${id}-v`}>{t("fb.opt_value")}</span>
          <span id={`${id}-l`}>{t("fb.opt_label")}</span>
          <span id={`${id}-i`}>{t("fb.opt_icon")}</span>
          <span id={`${id}-s`}>{t("fb.opt_score")}</span>
          <span className="sr-only">{t("fb.opt_actions")}</span>
        </div>
        {value.map((o, i) => {
          const errs = rowErrors(i);
          const n = i + 1;
          return (
            // biome-ignore lint/suspicious/noArrayIndexKey: rows are positional; a value edit must keep focus
            <div key={i} className="flex flex-col gap-1">
              <div className="grid grid-cols-2 gap-2 sm:grid-cols-[1fr_1.4fr_6rem_6rem_auto]">
                <Input
                  aria-label={t("fb.opt_value_n", { n })}
                  className="font-mono"
                  value={o.value}
                  maxLength={32}
                  spellCheck={false}
                  aria-invalid={errs.some((e) => e.error.startsWith("value")) || undefined}
                  onChange={(e) => set(i, { value: e.target.value })}
                />
                <Input
                  aria-label={t("fb.opt_label_n", { n })}
                  value={o.label}
                  maxLength={40}
                  aria-invalid={errs.some((e) => e.error === "label") || undefined}
                  onChange={(e) => set(i, { label: e.target.value })}
                />
                <Input
                  aria-label={t("fb.opt_icon_n", { n })}
                  value={o.icon ?? ""}
                  maxLength={16}
                  placeholder="👍"
                  onChange={(e) => set(i, { icon: e.target.value || null })}
                />
                <Input
                  aria-label={t("fb.opt_score_n", { n })}
                  type="number"
                  min={0}
                  max={1}
                  step="any"
                  className="tabular-nums"
                  value={Number.isFinite(o.score) ? String(o.score) : ""}
                  aria-invalid={errs.some((e) => e.error.startsWith("score")) || undefined}
                  onChange={(e) =>
                    set(i, { score: e.target.value === "" ? Number.NaN : Number(e.target.value) })
                  }
                />
                <div className="col-span-2 flex gap-1 sm:col-span-1">
                  <Button
                    size="icon-sm"
                    variant="ghost"
                    aria-label={t("fb.opt_up", { n })}
                    disabled={disabled || i === 0}
                    onClick={() => move(i, -1)}
                  >
                    <ArrowUp aria-hidden />
                  </Button>
                  <Button
                    size="icon-sm"
                    variant="ghost"
                    aria-label={t("fb.opt_down", { n })}
                    disabled={disabled || i === value.length - 1}
                    onClick={() => move(i, 1)}
                  >
                    <ArrowDown aria-hidden />
                  </Button>
                  <Button
                    size="icon-sm"
                    variant="ghost"
                    aria-label={t("fb.opt_remove", { n })}
                    disabled={disabled || value.length <= 2}
                    onClick={() => onChange(value.filter((_, j) => j !== i))}
                  >
                    <Trash2 aria-hidden />
                  </Button>
                </div>
              </div>
              {errs.map((e) => (
                <p key={e.error} role="alert" className="text-destructive-foreground text-xs">
                  {t(ERRORS[e.error])}
                </p>
              ))}
            </div>
          );
        })}
        {listError && (
          <p role="alert" className="text-destructive-foreground text-xs">
            {t(ERRORS[listError.error])}
          </p>
        )}
        {!disabled && (
          <div>
            <Button
              size="sm"
              variant="outline"
              disabled={value.length >= 10}
              onClick={() => onChange([...value, blankOption(value)])}
            >
              <Plus aria-hidden />
              {t("fb.opt_add")}
            </Button>
          </div>
        )}
      </fieldset>
      <OptionsPreview options={value} />
    </div>
  );
}

/** What the widget shows: the options in order, and the thumbs pair (lowest and highest score). */
export function OptionsPreview({ options }: { options: SentimentOption[] }) {
  const pair = thumbs(options.filter((o) => Number.isFinite(o.score)));
  return (
    <section
      aria-label={t("fb.opt_preview")}
      className="flex flex-col gap-2 rounded-lg border border-dashed p-3"
    >
      <h3 className="font-medium text-muted-foreground text-xs">{t("fb.opt_preview")}</h3>
      <div className="flex flex-wrap gap-2">
        {options.map((o, i) => (
          <span
            // biome-ignore lint/suspicious/noArrayIndexKey: a preview of positional rows
            key={i}
            className="inline-flex items-center gap-1.5 rounded-full border bg-background px-3 py-1 text-sm"
          >
            {o.icon && !/^[a-z-]+$/.test(o.icon) && <span aria-hidden>{o.icon}</span>}
            {o.label || <span className="text-muted-foreground">{o.value}</span>}
            <span className="text-muted-foreground text-xs tabular-nums">
              {Number.isFinite(o.score) ? formatNumber(o.score) : "?"}
            </span>
          </span>
        ))}
      </div>
      {pair && (
        <p className="flex items-center gap-2 text-muted-foreground text-xs">
          {t("fb.opt_thumbs")}
          <ThumbsDown className="size-3.5" aria-hidden /> {pair[0].label || pair[0].value}
          <ThumbsUp className="size-3.5" aria-hidden /> {pair[1].label || pair[1].value}
        </p>
      )}
    </section>
  );
}
