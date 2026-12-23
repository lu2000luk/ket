// Sending a document for signature (22 §14.1, §14.5): who signs in which order, how they prove who they are, what the
// mail says, and for an uploaded PDF where everybody signs. A saved envelope that was not sent is edited here too.
import { useNavigate } from "@tanstack/react-router";
import { GripVertical, Plus, Send, Trash2, UserRound } from "lucide-react";
import { useMemo, useRef, useState } from "react";
import { Installs } from "@/components/compliance/dsr-form/settings-panels";
import { Choice } from "@/components/data/parts";
import { ErrorFix } from "@/components/error-fix";
import { useMembers } from "@/components/feedback/parts";
import { LeaveGuard } from "@/components/legal/leave-guard";
import { DocumentFrame, useLegal, useProviders } from "@/components/legal/parts";
import { Dot, FieldPlacer, usePages } from "@/components/legal/placer";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { Panel } from "@/components/page";
import { QueryError } from "@/components/states";
import { ActionItems, type ActionList, ActionMenu, ContextMenu } from "@/components/ui/action-menu";
import { Alert, AlertDescription } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { ConfirmDialog } from "@/components/ui/confirm-dialog";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Menu, MenuPopup, MenuTrigger } from "@/components/ui/menu";
import { Skeleton } from "@/components/ui/skeleton";
import { Switch } from "@/components/ui/switch";
import { Textarea } from "@/components/ui/textarea";
import { Segmented } from "@/components/widgets/look-editor";
import { moveItem, useReorder } from "@/components/widgets/reorder";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import {
  type DocumentDetail,
  type Envelope,
  type LegalSettings,
  lg,
  lgOptions,
  type Party,
  type PlacedField,
  ROLES,
} from "@/lib/legal";
import {
  type EditSigner,
  fieldsInput,
  newSigner,
  signerProblem,
  signersInput,
  signersOf,
} from "@/lib/legal-signers";
import { toast } from "@/lib/toast";
import { cn, popIn } from "@/lib/utils";

/** Who signs a document as a rule: the roles its text has a place for, the party's signatory and this member. */
export function startSigners(
  detail: DocumentDetail,
  party: Party | null,
  settings: LegalSettings,
  me: string,
): EditSigner[] {
  const tags = new Set(detail.fields.map((f) => f.role as string));
  const roles = tags.size ? ROLES.filter((r) => tags.has(r)) : (["party", "owner"] as const);
  const authority = settings.signing_authorities.includes(me)
    ? me
    : settings.signing_authorities[0];
  return roles.map((role) =>
    role === "owner"
      ? newSigner(
          authority
            ? { role, member_id: authority }
            : {
                role,
                name: settings.company.signatory_name ?? "",
                title: settings.company.signatory_title ?? "",
                email: settings.company.email ?? "",
              },
        )
      : role === "party"
        ? newSigner({
            role,
            name: party?.signatory?.name ?? "",
            email: party?.signatory?.email ?? "",
            title: party?.signatory?.title ?? "",
          })
        : newSigner({ role }),
  );
}

interface Options {
  order: "sequential" | "parallel";
  message: string;
  expiry_days: string;
  reminder_days: string;
  reminder_max: string;
  provider: string;
  embedded: boolean;
  return_url: string;
}
const optionsOf = (e: Envelope | null, s: LegalSettings): Options => ({
  order: e?.order ?? "sequential",
  message: e?.message ?? "",
  expiry_days: e ? String(e.expiry_days) : "",
  reminder_days: e ? String(e.reminder_days) : "",
  reminder_max: e ? String(e.reminder_max) : "",
  provider: e?.provider ?? s.esign_provider,
  embedded: e?.embedded ?? false,
  return_url: e?.return_url ?? "",
});

export function EnvelopeEditor({
  detail,
  party,
  settings,
  envelope,
}: {
  detail: DocumentDetail;
  party: Party | null;
  settings: LegalSettings;
  /** the draft that is edited; a new one has none */
  envelope: Envelope | null;
}) {
  const { pid, org, me, params } = useLegal();
  const navigate = useNavigate();
  const { document: d, version: v } = detail;
  const [start] = useState(() => ({
    signers: envelope ? signersOf(envelope) : startSigners(detail, party, settings, me.member.id),
    fields: envelope?.fields ?? [],
    options: optionsOf(envelope, settings),
  }));
  const [signers, setSigners] = useState(start.signers);
  const [fields, setFields] = useState<PlacedField[]>(start.fields);
  const [o, setOptions] = useState(start.options);
  const [active, setActive] = useState(start.signers[0]?.id ?? "");
  const [sending, setSending] = useState(false);
  const [tried, setTried] = useState(false);
  const set = (p: Partial<Options>) => setOptions((x) => ({ ...x, ...p }));
  const members = useMembers(org.id);
  const vendors = useProviders();
  const uploaded = v?.source === "uploaded";
  const nameOf = (s: EditSigner) =>
    s.name.trim() ||
    (s.member_id && (members.get(s.member_id)?.name || members.get(s.member_id)?.email)) ||
    lg("role", s.role);

  const file = useOpQuery<{ data: string | null }>(
    "legal_documents.download",
    { project_id: pid, id: d.id, version: v?.version, inline: true },
    { enabled: uploaded && !detail.masked, staleTime: Number.POSITIVE_INFINITY },
  );
  const { pages, failed } = usePages(uploaded ? file.data?.data : null);

  // the server checks the signers for their provider: a new one needs them again
  const changed =
    !envelope ||
    o.provider !== start.options.provider ||
    JSON.stringify(signers) !== JSON.stringify(start.signers);
  const dirty = JSON.stringify({ signers, fields, options: o }) !== JSON.stringify(start);
  const problems = signers.map((s) => signerProblem(s, changed));
  const people = signers.filter((s) => s.role !== "cc");
  const unplaced = uploaded
    ? people.filter((s) => !fields.some((f) => f.signer === s.id && f.kind === "signature"))
    : [];
  const unlabelled = fields.some((f) => f.kind === "text" && !f.label?.trim());
  const blocked =
    problems.some(Boolean) || people.length === 0 || unlabelled
      ? t("lge.fix_signers")
      : unplaced.length > 0
        ? t("lge.needs_signature", { names: unplaced.map(nameOf).join(", ") })
        : null;

  const store = useOpMutation<Envelope>(
    envelope ? "legal_envelopes.update" : "legal_envelopes.create",
  );
  const send = useOpMutation<Envelope>("legal_envelopes.send");
  const input = () => {
    const number = (k: "expiry_days" | "reminder_days" | "reminder_max") =>
      o[k] !== "" && { [k]: Number(o[k]) };
    return {
      project_id: pid,
      ...(envelope ? { id: envelope.id } : { document_id: d.id }),
      ...(changed && { signers: signersInput(signers) }),
      ...(uploaded && { fields: fieldsInput(fields, signers) }),
      order: o.order,
      message: o.message.trim() || null,
      ...number("expiry_days"),
      ...number("reminder_days"),
      ...number("reminder_max"),
      provider: o.provider,
      embedded: o.embedded,
      return_url: o.return_url.trim() || null,
    };
  };
  const open = (id: string) =>
    void navigate({
      to: "/$org/$project/$env/compliance/legal/signatures/$envelopeId",
      params: { ...params, envelopeId: id },
      replace: true,
      ignoreBlocker: true,
    });
  const save = async () => {
    try {
      const e = await store.mutateAsync(input());
      toast.success(t("lge.saved"));
      open(e.id);
    } catch {
      // shown under the form
    }
  };
  const go = async () => {
    const e = await store.mutateAsync(input());
    try {
      await send.mutateAsync({ project_id: pid, id: e.id });
      toast.success(t("lge.sent"));
    } catch (err) {
      // it is saved, only not sent: its page says so and can send it again
      toast.error(err, t("lge.not_sent"));
    }
    open(e.id);
  };

  const list = (next: EditSigner[]) => {
    setSigners(next);
    // a signer who only gets a copy, or is gone, has no boxes
    const ids = new Set(next.filter((s) => s.role !== "cc").map((s) => s.id));
    setFields((f) => f.filter((x) => ids.has(x.signer ?? "")));
    if (!ids.has(active)) setActive(next.find((s) => ids.has(s.id))?.id ?? "");
  };
  const vendor = useRef(false);
  vendor.current = o.provider !== "ket";
  const remove = (s: EditSigner) => {
    const at = signers.indexOf(s);
    const boxes = fields.filter((f) => f.signer === s.id);
    list(signers.filter((x) => x.id !== s.id));
    // the undo of a toast adds to the signers and boxes there are then
    toast.undo(t("lge.signer_removed", { name: nameOf(s) }), () => {
      const back = { ...s, auto: s.auto && !vendor.current };
      setSigners((l) => [...l.slice(0, at), back, ...l.slice(at)]);
      setFields((f) => [...f, ...boxes]);
    });
  };
  const placer = people.map((s) => ({ id: s.id, name: nameOf(s), auto: s.auto }));
  return (
    <div className="flex min-w-0 flex-col gap-6 lg:grid lg:grid-cols-[minmax(340px,2fr)_minmax(0,3fr)] lg:items-start">
      <form
        aria-label={t("lge.editor")}
        onSubmit={(e) => {
          e.preventDefault();
          setTried(true);
          if (!blocked) setSending(true);
        }}
        className="flex min-w-0 flex-col gap-6"
      >
        <Signers
          signers={signers}
          onChange={list}
          onRemove={remove}
          problems={tried ? problems : signers.map(() => null)}
          sequential={o.order === "sequential"}
          onOrder={(order) => set({ order })}
          order={o.order}
          settings={settings}
          vendor={o.provider !== "ket"}
          nameOf={nameOf}
          dots={uploaded ? people.map((s) => s.id) : []}
          rolesOfText={uploaded ? null : new Set(detail.fields.map((f) => f.role as string))}
        />
        <OptionalFields>
          <OptionalField label={t("lge.message")} set={o.message !== ""}>
            <Field>
              <FieldLabel>{t("lge.message")}</FieldLabel>
              <Textarea
                rows={3}
                maxLength={2000}
                value={o.message}
                onChange={(e) => set({ message: e.target.value })}
              />
            </Field>
          </OptionalField>
          <OptionalField label={t("lge.expiry")} set={o.expiry_days !== ""}>
            <Days
              label={t("lge.expiry")}
              value={o.expiry_days}
              min={1}
              max={180}
              placeholder={settings.signing.expiry_days ?? 30}
              onChange={(expiry_days) => set({ expiry_days })}
            />
          </OptionalField>
          <OptionalField
            label={t("lge.reminders")}
            set={o.reminder_days !== "" || o.reminder_max !== ""}
          >
            <div className="grid grid-cols-2 gap-4">
              <Days
                label={t("lge.reminder_days")}
                value={o.reminder_days}
                min={0}
                max={90}
                placeholder={settings.signing.reminder_days ?? 3}
                onChange={(reminder_days) => set({ reminder_days })}
              />
              <Field>
                <FieldLabel>{t("lge.reminder_max")}</FieldLabel>
                <Input
                  type="number"
                  min={0}
                  max={20}
                  value={o.reminder_max}
                  placeholder={String(settings.signing.reminder_max ?? 3)}
                  onChange={(e) => set({ reminder_max: e.target.value })}
                />
              </Field>
            </div>
          </OptionalField>
          <OptionalField
            label={t("lge.provider")}
            set={o.provider !== settings.esign_provider || o.provider !== "ket"}
          >
            <Field>
              <FieldLabel>{t("lge.provider")}</FieldLabel>
              <div className="flex flex-wrap items-center gap-2">
                <Choice
                  label={t("lge.provider")}
                  value={o.provider}
                  options={vendors.options(o.provider)}
                  onChange={(provider) => {
                    // only a service signs inside an app: Ket mails its links itself
                    set({
                      provider,
                      ...(provider === "ket" && { embedded: false, return_url: "" }),
                    });
                    if (provider !== "ket")
                      setSigners((l) => l.map((s) => ({ ...s, auto: false })));
                  }}
                />
                <Installs of={vendors.installs} />
              </div>
            </Field>
          </OptionalField>
          {o.provider !== "ket" && (
            <OptionalField
              label={t("lge.embedded")}
              set={o.embedded}
              onOpen={() => set({ embedded: true })}
            >
              <Field>
                <div className="flex w-full items-center justify-between gap-3">
                  <FieldLabel>{t("lge.embedded")}</FieldLabel>
                  <Switch
                    aria-label={t("lge.embedded")}
                    checked={o.embedded}
                    onCheckedChange={(embedded) => set({ embedded })}
                  />
                </div>
                <Input
                  type="url"
                  aria-label={t("lge.return_url")}
                  placeholder="https://app.example.com/contracts/done"
                  value={o.return_url}
                  onChange={(e) => set({ return_url: e.target.value })}
                />
              </Field>
            </OptionalField>
          )}
        </OptionalFields>
        <ErrorFix error={store.error} />
        <div className="flex flex-wrap items-center justify-end gap-2">
          <Button
            type="button"
            variant="outline"
            disabled={problems.some(Boolean) || people.length === 0 || unlabelled}
            loading={store.isPending && !sending}
            onClick={() => {
              setTried(true);
              void save();
            }}
          >
            {t("lgd.save_draft")}
          </Button>
          <Button type="submit" disabled={tried && !!blocked} tooltip={blocked ?? undefined}>
            <Send aria-hidden />
            {t("lge.send")}
          </Button>
        </div>
      </form>
      <section aria-label={t("lge.document")} className="min-w-0 lg:sticky lg:top-6">
        {!uploaded ? (
          <DocumentFrame html={detail.html ?? ""} title={d.title} lang={v?.locale} />
        ) : file.isError ? (
          <QueryError error={file.error} retry={() => file.refetch()} className="" />
        ) : failed || detail.masked ? (
          <Alert variant="error">
            <AlertDescription>
              {detail.masked ? t("lgd.masked") : t("lge.unreadable")}
            </AlertDescription>
          </Alert>
        ) : pages ? (
          <FieldPlacer
            data={file.data?.data}
            pages={pages}
            signers={placer}
            fields={fields}
            onChange={setFields}
            signer={active}
            onSigner={setActive}
          />
        ) : (
          <Skeleton className="aspect-[1/1.3] w-full rounded-xl" />
        )}
      </section>
      <LeaveGuard dirty={dirty && !store.isPending && !store.isSuccess} />
      <ConfirmDialog
        open={sending}
        onOpenChange={setSending}
        destructive={false}
        title={t("lge.send_title", { number: d.number })}
        description={
          o.embedded
            ? t("lge.send_embedded")
            : t("lge.send_body", {
                names: (o.order === "sequential"
                  ? people.filter((s) => !s.auto).slice(0, 1)
                  : people
                )
                  .map(nameOf)
                  .join(", "),
              })
        }
        confirmLabel={t("lge.send")}
        onConfirm={go}
      />
    </div>
  );
}

function Days({
  label,
  value,
  min,
  max,
  placeholder,
  onChange,
}: {
  label: string;
  value: string;
  min: number;
  max: number;
  placeholder: unknown;
  onChange: (v: string) => void;
}) {
  return (
    <Field>
      <FieldLabel>{label}</FieldLabel>
      <Input
        type="number"
        min={min}
        max={max}
        value={value}
        placeholder={String(placeholder)}
        onChange={(e) => onChange(e.target.value)}
      />
    </Field>
  );
}

function Signers({
  signers,
  onChange,
  onRemove,
  problems,
  sequential,
  order,
  onOrder,
  settings,
  vendor,
  nameOf,
  dots,
  rolesOfText,
}: {
  signers: EditSigner[];
  onChange: (s: EditSigner[]) => void;
  onRemove: (s: EditSigner) => void;
  problems: ReturnType<typeof signerProblem>[];
  sequential: boolean;
  order: Options["order"];
  onOrder: (o: Options["order"]) => void;
  settings: LegalSettings;
  /** a vendor signs with its own checks: no email codes and no stored signatures of Ket */
  vendor: boolean;
  nameOf: (s: EditSigner) => string;
  /** the ids that have a colour in the placer, in its order */
  dots: string[];
  /** the roles the text has a signature field for; null when boxes are placed by hand */
  rolesOfText: Set<string> | null;
}) {
  const { org } = useLegal();
  const members = useMembers(org.id);
  const reorder = useReorder(signers, onChange);
  const authorities = settings.signing_authorities.map((id) => {
    const m = members.get(id);
    return { value: id, label: m?.name || m?.email || id };
  });
  const missing = useMemo(
    () => (rolesOfText ? [...rolesOfText].filter((r) => !signers.some((s) => s.role === r)) : []),
    [rolesOfText, signers],
  );
  return (
    <section aria-label={t("lge.signers")} className="flex min-w-0 flex-col gap-3">
      <div className="flex min-h-7 flex-wrap items-center justify-between gap-2">
        <h2 className="text-section">{t("lge.signers")}</h2>
        {signers.filter((s) => s.role !== "cc").length > 1 && (
          <Segmented
            label={t("lge.order")}
            value={order}
            options={[
              ["sequential", t("lge.in_turn")],
              ["parallel", t("lge.at_once")],
            ]}
            onChange={onOrder}
          />
        )}
      </div>
      <Panel className="p-1.5">
        <ul data-reorder="">
          {signers.map((s, i) => {
            const change = (p: Partial<EditSigner>) =>
              onChange(signers.map((x, n) => (n === i ? { ...x, ...p } : x)));
            const actions: ActionList = [
              ...(sequential
                ? [
                    {
                      id: "up",
                      label: t("dsrf.up"),
                      disabled: i === 0,
                      onSelect: () => onChange(moveItem(signers, i, i - 1)),
                    },
                    {
                      id: "down",
                      label: t("dsrf.down"),
                      disabled: i === signers.length - 1,
                      onSelect: () => onChange(moveItem(signers, i, i + 1)),
                    },
                  ]
                : []),
              {
                id: "remove",
                label: t("lge.remove_signer"),
                icon: <Trash2 aria-hidden />,
                destructive: true,
                confirm: "undo",
                onSelect: () => onRemove(s),
              },
            ];
            return (
              <ContextMenu
                key={s.id}
                actions={actions}
                render={<li />}
                {...reorder.item(i)}
                className="flex min-w-0 items-start gap-1.5 rounded-lg px-1 py-2 data-dragging:opacity-50 data-over:bg-brand-subtle"
              >
                {sequential && (
                  <button
                    type="button"
                    {...reorder.handle(i)}
                    aria-label={t("dsrf.move", { name: nameOf(s) })}
                    className="flex h-8 w-5 shrink-0 cursor-grab items-center justify-center rounded-md text-muted-foreground outline-none hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring active:cursor-grabbing"
                  >
                    <GripVertical className="size-4" aria-hidden />
                  </button>
                )}
                {dots.includes(s.id) && (
                  <Dot i={dots.indexOf(s.id)} className={cn("mt-2.75", popIn)} />
                )}
                <SignerForm
                  s={s}
                  change={change}
                  problem={problems[i]}
                  authorities={authorities}
                  stored={settings.stored_signatures.some(
                    (x) => x.member_id === s.member_id && x.auto_countersign,
                  )}
                  vendor={vendor}
                  extra={
                    rolesOfText !== null && s.role !== "cc" && !rolesOfText.has(s.role)
                      ? t("lge.no_place", { role: lg("role", s.role) })
                      : null
                  }
                />
                <ActionMenu
                  size="icon-sm"
                  label={t("lge.signer_actions", { name: nameOf(s) })}
                  actions={actions}
                />
              </ContextMenu>
            );
          })}
        </ul>
        {reorder.status}
        <div className="px-1 pt-1 pb-1">
          <Menu>
            <MenuTrigger render={<Button type="button" variant="outline" size="sm" />}>
              <Plus aria-hidden />
              {t("lge.add_signer")}
            </MenuTrigger>
            <MenuPopup align="start">
              <ActionItems
                run={(a) => void a.onSelect?.()}
                actions={ROLES.map((role) => ({
                  id: role,
                  label: lg("role", role),
                  onSelect: () =>
                    onChange([
                      ...signers,
                      newSigner({
                        role,
                        member_id:
                          role === "owner" ? (settings.signing_authorities[0] ?? null) : null,
                      }),
                    ]),
                }))}
              />
            </MenuPopup>
          </Menu>
        </div>
      </Panel>
      {missing.length > 0 && (
        <Alert variant="warning" role="status">
          <AlertDescription>
            {t("lge.role_missing", { roles: missing.map((r) => lg("role", r)).join(", ") })}
          </AlertDescription>
        </Alert>
      )}
    </section>
  );
}

function SignerForm({
  s,
  change,
  problem,
  authorities,
  stored,
  vendor,
  extra,
}: {
  s: EditSigner;
  change: (p: Partial<EditSigner>) => void;
  problem: ReturnType<typeof signerProblem>;
  authorities: { value: string; label: string }[];
  /** this member lets their stored signature be used */
  stored: boolean;
  vendor: boolean;
  extra: string | null;
}) {
  const member = s.role !== "cc" && s.member_id;
  const byEmail = s.role !== "cc" && !member;
  return (
    <div className="@container flex min-w-0 flex-1 flex-col gap-2">
      <div className="flex min-w-0 flex-wrap items-center gap-2">
        <Choice
          size="sm"
          className="min-w-28"
          label={t("lge.role")}
          value={s.role}
          options={lgOptions("role", ROLES)}
          onChange={(role) =>
            change({
              role: role as EditSigner["role"],
              ...(role === "cc" && { member_id: null, auto: false }),
            })
          }
        />
        {s.role === "owner" && (authorities.length > 0 || member) && (
          <Choice
            size="sm"
            className="min-w-0 flex-1"
            label={t("lge.member")}
            value={s.member_id ?? ""}
            options={[
              ...authorities.map((a) => ({ ...a, icon: <UserRound aria-hidden /> })),
              { value: "", label: t("lge.by_email"), icon: <Send aria-hidden /> },
            ]}
            onChange={(id) => change({ member_id: id || null, auto: false })}
          />
        )}
      </div>
      {!member && (
        <div className="grid gap-2 @xs:grid-cols-2">
          <Input
            size="sm"
            aria-label={t("lgp.name")}
            placeholder={t("lgp.name")}
            autoComplete="off"
            maxLength={100}
            aria-invalid={problem === "name" || undefined}
            value={s.name}
            onChange={(e) => change({ name: e.target.value })}
          />
          <Input
            size="sm"
            type="email"
            aria-label={t("lgp.email")}
            placeholder={t("lgp.email")}
            autoComplete="off"
            maxLength={254}
            aria-invalid={problem === "email" || undefined}
            value={s.email}
            onChange={(e) => change({ email: e.target.value })}
          />
        </div>
      )}
      {member && stored && !vendor && (
        <span className="flex min-h-7 items-center justify-between gap-3 text-body">
          {t("lge.auto")}
          <Switch
            aria-label={t("lge.auto")}
            checked={s.auto}
            onCheckedChange={(auto) => change({ auto })}
          />
        </span>
      )}
      {s.role !== "cc" && (
        <OptionalFields>
          <OptionalField label={t("lgp.title")} set={s.title !== ""}>
            <Input
              size="sm"
              aria-label={t("lgp.title")}
              placeholder={t("lgp.title")}
              maxLength={100}
              value={s.title}
              onChange={(e) => change({ title: e.target.value })}
            />
          </OptionalField>
          {byEmail && !vendor && (
            <OptionalField label={t("lge.verification")} set={s.verification !== ""}>
              <Choice
                size="sm"
                className="w-full"
                label={t("lge.verification")}
                value={s.verification}
                options={[
                  { value: "", label: t("lge.as_settings") },
                  ...lgOptions("ver", ["link_and_code", "link"]),
                ]}
                onChange={(v) => change({ verification: v as EditSigner["verification"] })}
              />
            </OptionalField>
          )}
          {byEmail && (
            <OptionalField
              label={t("lge.access_code")}
              set={s.access_code !== "" || problem === "code_again" || s.had_code}
            >
              <Field>
                <Input
                  size="sm"
                  aria-label={t("lge.access_code")}
                  placeholder={s.had_code ? t("lge.code_again") : t("lge.access_code")}
                  autoComplete="off"
                  maxLength={64}
                  aria-invalid={problem === "code" || problem === "code_again" || undefined}
                  value={s.access_code}
                  onChange={(e) => change({ access_code: e.target.value })}
                />
              </Field>
            </OptionalField>
          )}
        </OptionalFields>
      )}
      {(problem || extra) && (
        <p
          role={problem ? "alert" : undefined}
          className={cn(
            "text-meta",
            problem ? "text-destructive-foreground" : "text-warning-foreground",
          )}
        >
          {problem ? t(`lge.problem_${problem}`) : extra}
        </p>
      )}
    </div>
  );
}
