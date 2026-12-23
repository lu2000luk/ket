// What reaches us about legal documents (22 §13.2, §16.4): agreements customers ask for on a request page, and
// objections of subscribers and counterparties to a change of the sub-processors. The decisions with their dialogs, the
// same in the grid's row menus and in the drawer, and the drawer itself.

import { Link } from "@tanstack/react-router";
import { Ban, Check, FileText, MailCheck, PenLine, X } from "lucide-react";
import { type ReactNode, useState } from "react";
import { answerText } from "@/components/compliance/dsr-inbox";
import { MaybeMasked } from "@/components/compliance/parts";
import { CountryValue } from "@/components/data/parts";
import { Ago, Facts, Loaded, useSave } from "@/components/settings/kit";
import { StatusBadge } from "@/components/status-badge";
import { type ActionList, ActionMenu } from "@/components/ui/action-menu";
import { Alert, AlertDescription } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { ConfirmDialog } from "@/components/ui/confirm-dialog";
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
import { useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import { COMPANY, type LegalRequest, lg, REQUEST_TONE } from "@/lib/legal";
import type { RequestPage } from "@/lib/legal-page";
import { MemberName, useLegal, useTemplates } from "./parts";

export const RequestStatus = ({ status }: { status: string }) => (
  <StatusBadge status={status} tone={REQUEST_TONE[status] ?? "neutral"} label={lg("rst", status)} />
);

/** Who asks: the company they named, the counterparty we know, or their address. */
export const requestFrom = (r: LegalRequest): string | null =>
  r.party_name ?? r.company?.legal_name ?? r.name ?? r.email;

/** What a request is for: an objection, or the document by its template's name (`r.title` is the signer's job). */
export function useRequestTitle(): (r: LegalRequest) => string {
  const templates = useTemplates().data?.templates;
  return (r) =>
    r.type === "objection"
      ? t("lgr.objection")
      : (templates?.find((x) => x.key === r.template || x.id === r.template)?.name ??
        t("lgr.document"));
}

type What = "approve" | "reject";

/** The actions of a request with their dialogs; `onDecided` runs once one left the open ones. */
export function useRequestActions(onDecided: (id: string) => void): {
  actions: (r: LegalRequest) => ActionList;
  dialogs: ReactNode;
} {
  const { pid, base, canAdmin } = useLegal();
  const [open, setOpen] = useState<{ what: What; r: LegalRequest } | null>(null);
  const [last, setLast] = useState(open);
  if (open && open !== last) setLast(open);
  const r = (open ?? last)?.r;
  const [answer, setAnswer] = useState("");
  const approve = useSave("legal_requests.approve", undefined, t("lgr.approved"));
  const reject = useSave("legal_requests.reject", undefined, t("lgr.rejected"));
  const spam = useSave("legal_requests.mark_spam", undefined, t("lgr.spammed"));
  const resend = useSave("legal_requests.resend_verification", undefined, t("lgr.resent"));
  const start = (what: What, req: LegalRequest) => {
    setAnswer("");
    setOpen({ what, r: req });
  };
  const id = (x: LegalRequest) => ({ project_id: pid, id: x.id });

  const actions = (x: LegalRequest): ActionList => {
    const waits = x.status === "needs_review";
    const asked = x.type === "document";
    return [
      canAdmin &&
        waits && {
          id: "approve",
          label: asked ? t("lgr.approve") : t("lgr.follow"),
          icon: <Check aria-hidden />,
          onSelect: () => start("approve", x),
        },
      canAdmin &&
        waits && {
          id: "reject",
          label: t("lgr.reject"),
          icon: <X aria-hidden />,
          onSelect: () => start("reject", x),
        },
      canAdmin &&
        asked &&
        x.status === "unverified" && {
          id: "resend",
          label: t("lgr.resend"),
          icon: <MailCheck aria-hidden />,
          onSelect: () => resend.mutate(id(x)),
        },
      !!x.document_id && {
        id: "document",
        label: t("lge.open_document"),
        icon: <FileText aria-hidden />,
        href: `${base}/documents/${x.document_id}`,
      },
      !!x.envelope_id && {
        id: "envelope",
        label: t("lgd.open_envelope"),
        icon: <PenLine aria-hidden />,
        href: `${base}/signatures/${x.envelope_id}`,
      },
      canAdmin &&
        asked &&
        ["unverified", "verified", "needs_review"].includes(x.status) && {
          id: "spam",
          label: t("lgr.spam"),
          icon: <Ban aria-hidden />,
          destructive: true,
          confirm: { title: t("lgr.spam_title"), description: t("lgr.spam_body") },
          onSelect: () => spam.mutateAsync(id(x)).then(() => onDecided(x.id)),
        },
    ];
  };

  const asked = r?.type === "document";
  const text = answer.trim() || undefined;
  const answered = r && (r.masked || !!r.email);
  const field = (label: string) => (
    <Field>
      <FieldLabel>{label}</FieldLabel>
      <Textarea
        autoFocus
        rows={4}
        maxLength={5000}
        value={answer}
        onChange={(e) => setAnswer(e.target.value)}
      />
    </Field>
  );
  const dialogs = r && (
    <>
      <ConfirmDialog
        open={open?.what === "approve"}
        onOpenChange={(o) => !o && setOpen(null)}
        title={asked ? t("lgr.approve_title") : t("lgr.follow_title")}
        description={asked ? t("lgr.approve_body") : t("lgr.follow_body")}
        confirmLabel={asked ? t("lgr.approve") : t("lgr.follow")}
        destructive={false}
        extra={answered && field(asked ? t("lgr.message") : t("lgr.answer"))}
        onConfirm={() =>
          approve.mutateAsync({ ...id(r), answer: text }).then(() => onDecided(r.id))
        }
      />
      <ConfirmDialog
        open={open?.what === "reject"}
        onOpenChange={(o) => !o && setOpen(null)}
        title={asked ? t("lgr.reject_title") : t("lgr.reject_objection_title")}
        description={
          asked ? t("lgr.reject_body") : answered ? t("lgr.reject_objection_body") : undefined
        }
        confirmLabel={t("lgr.reject")}
        disabled={asked && !text}
        extra={answered && field(asked ? t("lgr.reason") : t("lgr.answer"))}
        onConfirm={() => reject.mutateAsync({ ...id(r), answer: text }).then(() => onDecided(r.id))}
      />
    </>
  );
  return { actions, dialogs };
}

export function RequestDrawer({
  id,
  actions,
  onClose,
  onPrev,
  onNext,
}: {
  id: string | undefined;
  actions: (r: LegalRequest) => ActionList;
  onClose: () => void;
  onPrev?: () => void;
  onNext?: () => void;
}) {
  const { pid } = useLegal();
  const title = useRequestTitle();
  // the closing drawer keeps its request while it slides out
  const [last, setLast] = useState(id);
  if (id && id !== last) setLast(id);
  const q = useOpQuery<LegalRequest>(
    "legal_requests.get",
    { project_id: pid, id: id ?? last ?? "" },
    { enabled: !!id },
  );
  const r = q.data;
  const list = r ? actions(r) : [];
  const buttons = ["reject", "approve"].flatMap((k) =>
    list.flatMap((a) => (a && typeof a === "object" && "id" in a && a.id === k ? [a] : [])),
  );
  const rest = list.filter(
    (a) => !(a && typeof a === "object" && "id" in a && buttons.some((b) => b === a)),
  );
  return (
    <Sheet open={!!id} onOpenChange={(o) => !o && onClose()}>
      <SheetPopup size="lg">
        <SheetHeader onPrev={onPrev} onNext={onNext}>
          <SheetTitle>{r ? title(r) : t("lgr.request")}</SheetTitle>
        </SheetHeader>
        <SheetBody>
          <Loaded q={q} rows={6}>
            {(d) => <Detail key={d.id} r={d} />}
          </Loaded>
        </SheetBody>
        {r && list.some(Boolean) && (
          <SheetFooter className="justify-between">
            {rest.some(Boolean) && <ActionMenu align="start" actions={rest} />}
            <span className="ms-auto flex flex-wrap justify-end gap-2">
              {buttons.map((a) => (
                <Button
                  key={a.id}
                  variant={a.id === "approve" ? "default" : "outline"}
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

const linkCls =
  "rounded-sm underline underline-offset-2 outline-none focus-visible:ring-2 focus-visible:ring-ring";

function Detail({ r }: { r: LegalRequest }) {
  const { pid, params } = useLegal();
  const custom = Object.entries(r.custom ?? {});
  const { data: page, isLoading } = useOpQuery<RequestPage>(
    "legal_request_pages.get",
    { project_id: pid, id: r.page_id ?? "" },
    { enabled: !!r.page_id, staleTime: 60_000, retry: false },
  );
  const label = (key: string) => {
    const texts = page?.custom_fields.find((f) => f.key === key)?.label ?? {};
    return texts[page?.locales[0] ?? "en"] ?? Object.values(texts)[0] ?? key.replace(/_/g, " ");
  };
  const answers = [
    ...Object.entries(r.vars ?? {}).map(([k, v]) => [k.replace(/_/g, " "), v] as const),
    ...custom.map(([k, v]) => [label(k), v] as const),
  ].filter(([, v]) => answerText(v) !== "");
  const row = (l: string, v: ReactNode): [string, ReactNode][] => (v ? [[l, v]] : []);
  return (
    <div className="flex flex-col gap-6">
      {(r.reason || r.error) && (
        <Alert variant={r.error ? "error" : r.status === "needs_review" ? "warning" : "info"}>
          <AlertDescription className="block break-words">
            {r.reason && <span className="block">{lg("why", r.reason)}</span>}
            {r.error && <span className="block">{r.error}</span>}
          </AlertDescription>
        </Alert>
      )}
      {r.text && (
        <blockquote className="whitespace-pre-wrap break-words rounded-xl bg-muted px-3 py-2 text-body">
          {r.text}
        </blockquote>
      )}
      <Facts
        items={[
          [t("lgd.status"), <RequestStatus key="s" status={r.status} />],
          [t("lgr.received"), <Ago key="r" at={r.created_at} />],
          ...row(
            t("lgr.confirmed"),
            r.type === "document" && (r.verified_at ? <Ago at={r.verified_at} /> : t("lg.no")),
          ),
          ...row(
            t("lgr.page"),
            r.page_id && (
              <Link
                to="/$org/$project/$env/compliance/legal/pages/$pageId"
                params={{ ...params, pageId: r.page_id }}
                search={{}}
                className={linkCls}
              >
                {isLoading ? <Skeleton className="h-5 w-32" /> : (page?.name ?? r.page_id)}
              </Link>
            ),
          ),
          ...row(
            r.type === "objection" ? t("lgr.about") : t("lge.document"),
            r.document_id && (
              <Link
                to="/$org/$project/$env/compliance/legal/documents/$documentId"
                params={{ ...params, documentId: r.document_id }}
                search={{}}
                className={linkCls}
              >
                {t("lg.open_document")}
                {r.type === "objection" &&
                  r.document_version &&
                  ` · ${t("lg.version_n", { n: r.document_version })}`}
              </Link>
            ),
          ),
          ...row(t("lgr.country"), r.country && <CountryValue code={r.country} />),
          ...row(t("lgr.decided_by"), r.decided_by && <MemberName id={r.decided_by} />),
          ...row(t("lgr.decided"), r.decided_at && <Ago at={r.decided_at} />),
        ]}
      />
      <Part title={t("lgr.from")}>
        {r.masked ? (
          <span>
            <MaybeMasked value={null} />
          </span>
        ) : (
          <Facts
            items={[
              ...row(t("lg.party"), r.party_name),
              ...row(t("lgp.company"), !r.party_name && r.company?.legal_name),
              ...COMPANY.flatMap((k) => {
                const v =
                  k !== "legal_name" && (r.company as Record<string, string | null> | null)?.[k];
                const shown = k === "country" && v ? <CountryValue key={k} code={v} /> : v;
                return v ? [[lg("co", k), shown] as [string, ReactNode]] : [];
              }),
              ...row(t("lgp.signatory"), r.name),
              ...row(lg("co", "signatory_title"), r.title),
              ...row(t("lgp.email"), r.email),
            ]}
          />
        )}
      </Part>
      {answers.length > 0 && (
        <Part title={t("lgr.answers")}>
          <dl className="flex flex-col gap-3">
            {answers.map(([k, v]) => (
              <div key={k} className="flex flex-col gap-0.5">
                <dt className="break-words text-meta text-muted-foreground first-letter:uppercase">
                  {k}
                </dt>
                <dd className="whitespace-pre-wrap break-words text-body">{answerText(v)}</dd>
              </div>
            ))}
          </dl>
        </Part>
      )}
      {r.answer && (
        <Part title={t("lgr.answer")}>
          <p className="whitespace-pre-wrap break-words text-body">{r.answer}</p>
        </Part>
      )}
    </div>
  );
}
