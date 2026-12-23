// The legal helper on a document (22 §17, `legal_assist.run`): compare it with what the install does, explain it, or
// review the text a customer sent back. Every answer shows its disclaimer; a quote the helper could not find in the
// text says so. The agent panel has the same tasks with the rest of its tools.
import { FileUp, MessageSquareText, Sparkles } from "lucide-react";
import { type ReactNode, useRef, useState } from "react";
import { useAgent } from "@/components/agent/panel";
import { ErrorFix } from "@/components/error-fix";
import { useLegal } from "@/components/legal/parts";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Field, FieldLabel } from "@/components/ui/field";
import {
  Sheet,
  SheetBody,
  SheetFooter,
  SheetHeader,
  SheetPopup,
  SheetTitle,
} from "@/components/ui/sheet";
import { Skeleton } from "@/components/ui/skeleton";
import { Textarea } from "@/components/ui/textarea";
import { useOpMutation } from "@/lib/api";
import { type MessageKey, t } from "@/lib/i18n";
import { type AssistResult, type LegalDocument, toBase64 } from "@/lib/legal";
import { cn, popIn } from "@/lib/utils";

export interface AssistAsk {
  task: "check" | "explain" | "review";
  document: LegalDocument;
}

export function AssistSheet({ ask, onClose }: { ask: AssistAsk | null; onClose: () => void }) {
  const [last, setLast] = useState(ask);
  if (ask && ask !== last) setLast(ask);
  const shown = ask ?? last;
  return (
    <Sheet open={!!ask} onOpenChange={(o) => !o && onClose()}>
      <SheetPopup size="md">
        <SheetHeader>
          <SheetTitle>{shown && t(`lga.${shown.task}`)}</SheetTitle>
          {shown && (
            <p className="truncate text-meta text-muted-foreground">
              {shown.document.number} · {shown.document.title}
            </p>
          )}
        </SheetHeader>
        {shown && <Ask key={`${shown.task}-${shown.document.id}`} ask={shown} onClose={onClose} />}
      </SheetPopup>
    </Sheet>
  );
}

function Ask({ ask, onClose }: { ask: AssistAsk; onClose: () => void }) {
  const { pid, env } = useLegal();
  const agent = useAgent();
  const input = useRef<HTMLInputElement>(null);
  const [file, setFile] = useState<File | null>(null);
  const [prompt, setPrompt] = useState("");
  const run = useOpMutation<AssistResult>("legal_assist.run");
  const review = ask.task === "review";
  const start = async () => {
    run.mutate({
      project_id: pid,
      env_id: env.id,
      task: ask.task,
      document_id: ask.document.id,
      ...(prompt.trim() && { prompt: prompt.trim() }),
      ...(review && file && { file: { name: file.name, data: await toBase64(file) } }),
    });
  };
  const r = run.data;
  return (
    <>
      <SheetBody className="flex flex-col gap-5">
        {review && (
          <div className="flex items-center gap-3">
            <input
              ref={input}
              type="file"
              accept=".docx,.pdf,.txt,.md"
              aria-label={t("lga.their_file")}
              className="sr-only"
              tabIndex={-1}
              onChange={(e) => {
                setFile(e.target.files?.[0] ?? null);
                e.target.value = "";
              }}
            />
            <Button type="button" variant="outline" onClick={() => input.current?.click()}>
              <FileUp aria-hidden />
              {t("lga.their_file")}
            </Button>
            <span className="min-w-0 truncate text-body text-muted-foreground">
              {file?.name ?? t("lga.file_kinds")}
            </span>
          </div>
        )}
        <Field>
          <FieldLabel>{t("lga.focus")}</FieldLabel>
          <Textarea
            rows={2}
            maxLength={8000}
            value={prompt}
            placeholder={t(`lga.focus_${ask.task}`)}
            onChange={(e) => setPrompt(e.target.value)}
          />
        </Field>
        <div aria-live="polite" aria-busy={run.isPending} className="flex flex-col gap-5">
          {run.isPending && (
            <div role="status" aria-label={t("lga.working")} className="flex flex-col gap-3">
              <Skeleton className="h-4 w-3/4" />
              <Skeleton className="h-16 w-full" />
              <Skeleton className="h-16 w-full" />
            </div>
          )}
          {!run.isPending && r && <Answer r={r} />}
          {!run.isPending && <ErrorFix error={run.error} />}
        </div>
      </SheetBody>
      <SheetFooter className="justify-between">
        {agent ? (
          <Button
            type="button"
            variant="ghost"
            onClick={() => {
              onClose();
              agent.ask({
                text: t("lga.agent_text", {
                  task: t(`lga.${ask.task}`),
                  number: ask.document.number,
                }),
              });
            }}
          >
            <MessageSquareText aria-hidden />
            {t("lga.in_agent")}
          </Button>
        ) : (
          <span />
        )}
        <Button
          type="button"
          loading={run.isPending}
          disabled={review && !file}
          onClick={() => void start()}
        >
          <Sparkles aria-hidden />
          {r ? t("lga.again") : t(`lga.run_${ask.task}`)}
        </Button>
      </SheetFooter>
    </>
  );
}

const RISK = { high: "error", medium: "warning", low: "secondary" } as const;

function Risk({ level }: { level: string }) {
  return (
    <Badge variant={RISK[level as keyof typeof RISK] ?? "secondary"}>
      {t(`lga.risk_${level}` as MessageKey)}
    </Badge>
  );
}

function Quote({ children, verified }: { children: ReactNode; verified: boolean }) {
  return (
    <blockquote
      className={cn(
        "border-s-2 ps-3 text-body text-muted-foreground",
        !verified && "border-warning-foreground/50 border-dashed",
      )}
    >
      {children}
      {!verified && (
        <span className="ms-2 text-meta text-warning-foreground">{t("lga.unverified")}</span>
      )}
    </blockquote>
  );
}

/** The answer of any task: what it found, worst first, under the summary and over the disclaimer. */
export function Answer({ r }: { r: AssistResult }) {
  const nothing =
    r.status !== "failed" &&
    !r.summary &&
    !r.text &&
    [r.findings, r.deviations, r.explanation, r.ask].every((l) => !l?.length);
  return (
    <div className={cn("flex flex-col gap-5", popIn)}>
      {(r.summary || r.text) && (
        <p className="whitespace-pre-wrap text-body">{r.summary ?? r.text}</p>
      )}
      {r.errors?.map((e) => (
        <p key={e.message} role="alert" className="text-body text-destructive-foreground">
          {e.message}
        </p>
      ))}
      {nothing && <p className="text-body">{t("lga.nothing")}</p>}
      {!!r.findings?.length && (
        <ul className="flex flex-col gap-4">
          {r.findings.map((f) => (
            <li key={`${f.kind}-${f.message}`} className="flex flex-col gap-1.5">
              <span className="flex items-start gap-2">
                <Risk level={f.severity} />
                <span className="min-w-0 text-body">{f.message}</span>
              </span>
              {f.quote && <Quote verified={f.verified}>{f.quote}</Quote>}
              {f.fix && <p className="text-body text-muted-foreground">{f.fix}</p>}
            </li>
          ))}
        </ul>
      )}
      {!!r.deviations?.length && (
        <ul className="flex flex-col gap-5">
          {r.deviations.map((d) => (
            <li key={`${d.clause}-${d.issue}`} className="flex flex-col gap-2">
              <span className="flex items-start gap-2">
                <Risk level={d.risk} />
                <span className="min-w-0 text-body">
                  {d.clause && <strong className="font-medium">{d.clause}: </strong>}
                  {d.issue}
                </span>
              </span>
              {d.ours && (
                <del className="bg-destructive/8 px-2 py-1 text-body text-destructive-foreground decoration-1">
                  {d.ours}
                </del>
              )}
              {d.theirs && (
                <ins className="bg-success/8 px-2 py-1 text-body text-success-foreground decoration-1">
                  {d.theirs}
                </ins>
              )}
              {!d.verified && (
                <span className="text-meta text-warning-foreground">{t("lga.unverified")}</span>
              )}
              {d.suggestion && <p className="text-body text-muted-foreground">{d.suggestion}</p>}
            </li>
          ))}
        </ul>
      )}
      {!!r.explanation?.length && (
        <ol className="flex flex-col gap-4">
          {r.explanation.map((x) => (
            <li key={`${x.clause}-${x.text}`} className="flex flex-col gap-1.5">
              {x.clause && <h3 className="font-medium text-body">{x.clause}</h3>}
              <p className="text-body">{x.text}</p>
              {x.quote && <Quote verified={x.verified}>{x.quote}</Quote>}
            </li>
          ))}
        </ol>
      )}
      <p className="border-t pt-3 text-meta text-muted-foreground">{r.disclaimer}</p>
    </div>
  );
}
