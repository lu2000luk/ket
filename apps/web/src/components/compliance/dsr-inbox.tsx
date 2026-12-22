// The decision on a data request submission (14 §15, §17): its actions with their dialogs, the same in the grid's row
// menus and in the drawer, and the drawer itself with who asked, what they wrote, their documents and the messages.
import { Link, useParams } from "@tanstack/react-router";
import {
  Ban,
  Check,
  FileText,
  MailCheck,
  MessageCircleQuestionMark,
  SquareArrowOutUpRight,
  X,
} from "lucide-react";
import { type ReactNode, useState } from "react";
import { DsrStatus, Due, MaybeMasked } from "@/components/compliance/parts";
import { Choice } from "@/components/data/parts";
import { Ago, Facts, Loaded, useSave } from "@/components/settings/kit";
import { type ActionList, ActionMenu } from "@/components/ui/action-menu";
import { Alert, AlertDescription } from "@/components/ui/alert";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { ConfirmDialog } from "@/components/ui/confirm-dialog";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import {
  Sheet,
  SheetBody,
  SheetFooter,
  SheetHeader,
  SheetPopup,
  SheetTitle,
} from "@/components/ui/sheet";
import { Textarea } from "@/components/ui/textarea";
import { useOpQuery } from "@/lib/api";
import { formatBytes } from "@/lib/crashes";
import { dsrLabel, type Submission, type SubmissionDetail, undecided } from "@/lib/dsr";
import { type MessageKey, t } from "@/lib/i18n";
import { cn } from "@/lib/utils";

type What = "accept" | "reject" | "ask";
const SUBJECT_KINDS = ["app_user_id", "user_id", "anonymous_id", "email"] as const;

export type SubmissionActions = (s: Submission, contact?: boolean) => ActionList;

/** The actions of a submission with their dialogs; `onDecided` runs once one left the open ones. */
export function useSubmissionActions({
  envId,
  canWrite,
  onDecided,
}: {
  envId: string;
  canWrite: boolean;
  onDecided: (id: string | undefined) => void;
}): { actions: SubmissionActions; dialogs: ReactNode } {
  const params = useParams({ strict: false }) as { org: string; project: string; env: string };
  const [open, setOpen] = useState<{ what: What; s: Submission } | null>(null);
  const [last, setLast] = useState(open);
  if (open && open !== last) setLast(open);
  const shown = open ?? last;
  const [text, setText] = useState("");
  const [subject, setSubject] = useState({ kind: "", value: "" });
  const accept = useSave("dsr_submissions.accept", undefined, t("dsri.accepted"));
  const reject = useSave("dsr_submissions.reject", undefined, t("dsri.rejected"));
  const ask = useSave("dsr_submissions.request_info", undefined, t("dsri.asked"));
  const spam = useSave("dsr_submissions.mark_spam", undefined, t("dsri.spammed"));
  const resend = useSave("dsr_submissions.resend_verification", undefined, t("dsri.resent"));
  const start = (what: What, s: Submission) => {
    setText("");
    setSubject({ kind: "", value: "" });
    setOpen({ what, s });
  };
  const id = (s: Submission) => ({ env_id: envId, id: s.id });

  const actions: SubmissionActions = (s, contact = true) => {
    const waits = undecided(s.status);
    const closed = s.status === "accepted" || s.status === "rejected" || !!s.redacted_at;
    return [
      canWrite &&
        (waits || (s.status === "spam" && !s.redacted_at)) && {
          id: "accept",
          label: waits ? t("dsri.accept") : t("dsri.not_spam"),
          icon: <Check aria-hidden />,
          onSelect: () => start("accept", s),
        },
      canWrite &&
        waits && {
          id: "ask",
          label: t("dsri.ask"),
          icon: <MessageCircleQuestionMark aria-hidden />,
          disabled: contact ? undefined : t("dsri.no_contact"),
          onSelect: () => start("ask", s),
        },
      canWrite &&
        waits && {
          id: "reject",
          label: t("dsri.reject"),
          icon: <X aria-hidden />,
          onSelect: () => start("reject", s),
        },
      canWrite &&
        (s.status === "unverified" || (s.status === "accepted" && s.type === "access")) && {
          id: "resend",
          label: s.status === "unverified" ? t("dsri.resend") : t("dsri.resend_export"),
          icon: <MailCheck aria-hidden />,
          onSelect: () => resend.mutate(id(s)),
        },
      !!s.dsr_id && {
        id: "dsr",
        label: t("dsri.became"),
        icon: <SquareArrowOutUpRight aria-hidden />,
        href: `/${params.org}/${params.project}/${params.env}/compliance/requests/${s.dsr_id}`,
      },
      canWrite &&
        !closed &&
        s.status !== "spam" && {
          id: "spam",
          label: t("dsri.spam"),
          icon: <Ban aria-hidden />,
          destructive: true,
          confirm: { title: t("dsri.spam_title"), description: t("dsri.spam_body") },
          onSelect: () => spam.mutateAsync(id(s)).then(() => onDecided(s.id)),
        },
    ];
  };

  const s = shown?.s;
  const dialog = (what: What) => ({
    open: open?.what === what,
    onOpenChange: (o: boolean) => !o && setOpen(null),
  });
  const message = (label: string, max: number) => (
    <Field>
      <FieldLabel>{label}</FieldLabel>
      <Textarea
        autoFocus
        rows={4}
        maxLength={max}
        value={text}
        onChange={(e) => setText(e.target.value)}
      />
    </Field>
  );
  const dialogs = s && (
    <>
      <ConfirmDialog
        {...dialog("accept")}
        title={t("dsri.accept_title")}
        description={s.type === "erase" ? t("dsri.accept_erase") : t("dsri.accept_other")}
        confirmLabel={t("dsri.accept")}
        destructive={s.type === "erase"}
        disabled={subject.kind !== "" && !subject.value.trim()}
        extra={
          <div className="flex flex-wrap items-end gap-3">
            <Field className="min-w-44">
              <FieldLabel>{t("dsri.subject")}</FieldLabel>
              <Choice
                className="w-full"
                label={t("dsri.subject")}
                value={subject.kind}
                options={[
                  {
                    value: "",
                    label: s.matched ? t("dsri.subject_match") : t("dsri.subject_typed"),
                  },
                  ...SUBJECT_KINDS.map((k) => ({
                    value: k,
                    label: t(`dsri.id_${k}` as MessageKey),
                  })),
                ]}
                onChange={(kind) => setSubject((v) => ({ ...v, kind }))}
              />
            </Field>
            {subject.kind && (
              <Input
                autoFocus
                className="min-w-44 flex-1 font-mono"
                aria-label={t("dsri.subject_value")}
                maxLength={512}
                value={subject.value}
                onChange={(e) => setSubject((v) => ({ ...v, value: e.target.value }))}
              />
            )}
          </div>
        }
        onConfirm={() =>
          accept
            .mutateAsync({
              ...id(s),
              subject: subject.kind ? { [subject.kind]: subject.value.trim() } : undefined,
            })
            .then(() => onDecided(s.id))
        }
      />
      <ConfirmDialog
        {...dialog("reject")}
        title={t("dsri.reject_title")}
        description={t("dsri.reject_body")}
        confirmLabel={t("dsri.reject")}
        disabled={!text.trim()}
        extra={message(t("dsri.reject_reason"), 4000)}
        onConfirm={() =>
          reject.mutateAsync({ ...id(s), reason: text.trim() }).then(() => onDecided(s.id))
        }
      />
      <ConfirmDialog
        {...dialog("ask")}
        title={t("dsri.ask_title")}
        description={t("dsri.ask_body")}
        confirmLabel={t("dsri.ask_send")}
        destructive={false}
        disabled={!text.trim()}
        extra={message(t("dsri.ask_message"), 10_000)}
        onConfirm={() => ask.mutateAsync({ ...id(s), message: text.trim() })}
      />
    </>
  );
  return { actions, dialogs };
}

const proof = (via: string) => {
  const kind = via.split(":")[0];
  return kind === "email" || kind === "user_token" || kind === "app" || kind === "manual"
    ? t(`dsri.p_${kind}`)
    : via;
};

export function SubmissionDrawer({
  envId,
  id,
  actions,
  onClose,
  onPrev,
  onNext,
}: {
  envId: string;
  id: string | undefined;
  actions: SubmissionActions;
  onClose: () => void;
  onPrev?: () => void;
  onNext?: () => void;
}) {
  // the closing drawer keeps its submission while it slides out
  const [last, setLast] = useState(id);
  if (id && id !== last) setLast(id);
  const q = useOpQuery<SubmissionDetail>(
    "dsr_submissions.get",
    { env_id: envId, id: id ?? last ?? "" },
    { enabled: !!id },
  );
  const s = q.data;
  const list = s ? actions(s as Submission, !!s.contact_email || s.identity == null) : [];
  const buttons = ["ask", "reject", "accept"].flatMap((k) =>
    list.flatMap((a) => (a && typeof a === "object" && "id" in a && a.id === k ? [a] : [])),
  );
  return (
    <Sheet open={!!id} onOpenChange={(o) => !o && onClose()}>
      <SheetPopup size="lg">
        <SheetHeader onPrev={onPrev} onNext={onNext}>
          <SheetTitle>{s ? dsrLabel("t", s.type) : t("dsri.request")}</SheetTitle>
        </SheetHeader>
        <SheetBody>
          <Loaded q={q} rows={6}>
            {(d) => <Detail key={d.id} s={d} />}
          </Loaded>
        </SheetBody>
        {s && (
          <SheetFooter className="justify-between">
            <ActionMenu
              align="start"
              actions={list.filter(
                (a) => !(a && typeof a === "object" && "id" in a && buttons.some((b) => b === a)),
              )}
            />
            <span className="ms-auto flex flex-wrap justify-end gap-2">
              {buttons.map((a) => (
                <Button
                  key={a.id}
                  variant={a.id === "accept" ? "default" : "outline"}
                  disabled={!!a.disabled}
                  tooltip={typeof a.disabled === "string" ? a.disabled : undefined}
                  onClick={() => void a.onSelect?.()}
                >
                  {a.label}
                </Button>
              ))}
            </span>
          </SheetFooter>
        )}
      </SheetPopup>
    </Sheet>
  );
}

function Part({ title, children }: { title: string; children: ReactNode }) {
  return (
    <section aria-label={title} className="flex min-w-0 flex-col gap-2">
      <h3 className="text-section">{title}</h3>
      {children}
    </section>
  );
}

/** An answer as text: a list joined, a checkbox as yes or no. */
export function answerText(v: unknown): string {
  if (Array.isArray(v)) return v.map(answerText).join(", ");
  if (typeof v === "boolean") return v ? t("dsri.yes") : t("dsri.no");
  return v == null ? "" : String(v);
}

function Detail({ s }: { s: SubmissionDetail }) {
  const params = useParams({ strict: false }) as { org: string; project: string; env: string };
  // the server withholds all of them together without pii:read
  const masked = s.identity == null && !s.redacted_at;
  const answers = Object.entries(s.answers ?? {});
  const field = (key: string | undefined) => s.fields?.find((f) => f.key === key);
  /** A choice under its label; a removed one, and any other answer, as it is. */
  const said = (key: string, v: unknown): unknown =>
    Array.isArray(v)
      ? v.map((x) => said(key, x))
      : (field(key)?.options?.find((o) => o.value === v)?.label ?? v);
  const client = (s.client ?? {}) as Record<string, string | undefined>;
  return (
    <div className="flex flex-col gap-6">
      {s.reason && (
        <Alert variant={s.status === "needs_review" ? "warning" : "info"}>
          <AlertDescription className="block first-letter:uppercase">{s.reason}</AlertDescription>
        </Alert>
      )}
      <Facts
        items={[
          [t("dsri.status"), <DsrStatus key="s" status={s.status} waiting={s.waiting_for_reply} />],
          ...(undecided(s.status)
            ? [[t("dsr.deadline"), <Due key="d" at={s.deadline_at} />] as [string, ReactNode]]
            : []),
          [t("dsr.jurisdiction"), dsrLabel("j", s.jurisdiction)],
          [
            t("dsri.proof"),
            s.verified_via?.length ? s.verified_via.map(proof).join(", ") : t("dsri.unproven"),
          ],
          [t("dsri.received"), <Ago key="r" at={s.submitted_at} />],
          [
            t("dsri.form"),
            <Link
              key="f"
              to="/$org/$project/$env/compliance/requests/forms/$formId"
              params={{ ...params, formId: s.form_id ?? "" }}
              className="rounded-sm underline underline-offset-2 outline-none focus-visible:ring-2 focus-visible:ring-ring"
            >
              {s.form?.name}
            </Link>,
          ],
          [
            t("dsri.source"),
            [t(`dsri.src_${s.source ?? "page"}` as MessageKey), client.country, client.browser]
              .filter(Boolean)
              .join(" · "),
          ],
          ...(s.dsr_id
            ? [
                [
                  t("dsri.became"),
                  <Link
                    key="dsr"
                    to="/$org/$project/$env/compliance/requests/$requestId"
                    params={{ ...params, requestId: s.dsr_id }}
                    className="rounded-sm font-mono text-mono underline underline-offset-2 outline-none focus-visible:ring-2 focus-visible:ring-ring"
                  >
                    {s.dsr_id}
                  </Link>,
                ] as [string, ReactNode],
              ]
            : []),
        ]}
      />
      {s.redacted_at ? (
        <p className="text-body text-muted-foreground">{t("dsri.redacted")}</p>
      ) : (
        <>
          <Part title={t("dsri.person")}>
            {masked ? (
              <span>
                <MaybeMasked value={null} />
              </span>
            ) : (
              <>
                <Facts
                  items={Object.entries(s.identity ?? {}).map(([k, v]) => [
                    dsrLabel("k", k),
                    String(v),
                    true,
                  ])}
                />
                {s.matched_user_id ? (
                  <div className="flex items-center gap-2 text-body">
                    <Badge variant="success">{t("dsri.matched")}</Badge>
                    <Link
                      to="/$org/$project/$env/users/$userId"
                      params={{ ...params, userId: s.matched_user_id }}
                      className="truncate rounded-sm font-mono text-mono underline underline-offset-2 outline-none focus-visible:ring-2 focus-visible:ring-ring"
                    >
                      {s.matched_user_id}
                    </Link>
                  </div>
                ) : (
                  s.status !== "unverified" && (
                    <p className="text-body text-muted-foreground">{t("dsri.not_matched")}</p>
                  )
                )}
              </>
            )}
          </Part>
          {answers.length > 0 && (
            <Part title={t("dsri.answers")}>
              <dl className="flex flex-col gap-3">
                {answers.map(([k, v]) => (
                  <div key={k} className="flex flex-col gap-0.5">
                    <dt className="break-words text-meta text-muted-foreground">
                      {field(k)?.label ?? k}
                    </dt>
                    <dd className="whitespace-pre-wrap break-words text-body">
                      {answerText(said(k, v))}
                    </dd>
                  </div>
                ))}
              </dl>
            </Part>
          )}
          {(s.documents ?? []).length > 0 && (
            <Part title={t("dsri.documents")}>
              <ul className="flex flex-col gap-1">
                {(s.documents ?? []).map((d) => (
                  <li key={d.id}>
                    <a
                      href={d.url ?? undefined}
                      target="_blank"
                      rel="noreferrer"
                      className="flex min-h-9 items-center gap-2 rounded-lg px-2 text-body outline-none hover:bg-muted focus-visible:ring-2 focus-visible:ring-ring"
                    >
                      <FileText className="size-4 shrink-0 text-muted-foreground" aria-hidden />
                      <span className="min-w-0 flex-1 truncate">
                        {field(d.field)?.label ?? d.field}
                      </span>
                      <span className="text-meta text-muted-foreground tabular-nums">
                        {[d.type?.split("/")[1]?.toUpperCase(), formatBytes(d.size ?? 0)].join(
                          " · ",
                        )}
                      </span>
                    </a>
                  </li>
                ))}
              </ul>
            </Part>
          )}
          {((s.messages ?? []).length > 0 || s.waiting_for_reply) && (
            <Part title={t("dsri.thread")}>
              <ol className="flex flex-col gap-2">
                {(s.messages ?? []).map((m) => (
                  <li
                    key={`${m.from}${m.at}`}
                    className={cn(
                      "flex max-w-[85%] flex-col gap-1 rounded-xl px-3 py-2",
                      m.from === "member" ? "self-end bg-brand-subtle" : "self-start bg-muted",
                    )}
                  >
                    <span className="flex items-baseline gap-2 text-meta text-muted-foreground">
                      {m.from === "member" ? t("dsri.you") : t("dsri.requester")}
                      <Ago at={m.at} />
                    </span>
                    <span className="whitespace-pre-wrap break-words text-body">{m.text}</span>
                  </li>
                ))}
              </ol>
              {s.waiting_for_reply && (
                <p className="text-meta text-muted-foreground">{t("dsri.waiting")}</p>
              )}
            </Part>
          )}
        </>
      )}
    </div>
  );
}
