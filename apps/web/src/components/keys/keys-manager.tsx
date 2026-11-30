// API keys and personal tokens (08 §2.5 `/:org/settings/api-keys`, `/account/tokens`; R-19, #146): list, create with
// the grant matrix, show a token once, rotate with grace, revoke, edit restrictions, usage, audit and "would it be
// allowed" checks. Everything goes through the keys.* Ops.
import { useInfiniteQuery } from "@tanstack/react-query";
import { Copy, KeyRound, MoreHorizontal, Plus, TriangleAlert } from "lucide-react";
import { type FormEvent, type ReactNode, useId, useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { KpiCard, KpiStrip } from "@/components/kpi";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { Panel } from "@/components/page";
import { Ago } from "@/components/settings/kit";
import { Delayed, EmptyState, KpiStripSkeleton, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";
import {
  AlertDialog,
  AlertDialogClose,
  AlertDialogDescription,
  AlertDialogFooter,
  AlertDialogHeader,
  AlertDialogPopup,
  AlertDialogTitle,
} from "@/components/ui/alert-dialog";
import { Button } from "@/components/ui/button";
import { CopyValue } from "@/components/ui/copy-value";
import {
  Dialog,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { Menu, MenuItem, MenuPopup, MenuTrigger } from "@/components/ui/menu";
import { Picker } from "@/components/ui/picker";
import { Radio, RadioGroup } from "@/components/ui/radio-group";
import { SegmentedControl, SegmentedControlItem } from "@/components/ui/segmented-control";
import {
  Sheet,
  SheetBody,
  SheetDescription,
  SheetFooter,
  SheetHeader,
  SheetPopup,
  SheetTitle,
} from "@/components/ui/sheet";
import { Switch } from "@/components/ui/switch";
import { Tabs, TabsList, TabsPanel, TabsTab } from "@/components/ui/tabs";
import { Textarea } from "@/components/ui/textarea";
import { ApiError, type OpInput, useApi, useOpMutation, useOpQuery } from "@/lib/api";
import { formatDateTime, formatNumber, type MessageKey, t } from "@/lib/i18n";
import {
  type ApiKey,
  type AuditEntry,
  type ExpiryChoice,
  emptyRow,
  expiresAt,
  fitsMatrix,
  type GrantRow,
  grantLabel,
  grantsToRows,
  type KeyKind,
  keyState,
  matrixProblem,
  parseList,
  rowsToGrants,
  SURFACES,
  sameGrants,
  type Usage,
  type UsageCount,
  type UsageRow,
} from "@/lib/keys";
import type { MeOrg } from "@/lib/session";
import { errorMessage, toast } from "@/lib/toast";
import { GrantEditor } from "./grant-editor";
import { UsageChart } from "./usage-chart";

export interface KeysScope {
  /** `org`: the org's API keys (sat, sk, pk); `account`: the member's personal access tokens (pat) */
  mode: "org" | "account";
  org: MeOrg;
  memberId: string;
  canWrite: boolean;
}

const kindLabel = (k: string) => t(`keys.kind.${k}` as MessageKey);
const surfaceLabel = (s: string) => t(`keys.surface.${s}` as MessageKey);

/** A labelled radio group of `[value, label]` options (house RadioGroup). */
function Choice<T extends string>({
  label,
  value,
  options,
  onChange,
  disabled,
}: {
  label: string;
  value: T;
  /** value, label, disabled, description (any description turns the options into radio cards) */
  options: [T, string, boolean?, string?][];
  onChange: (v: T) => void;
  disabled?: boolean;
}) {
  const cards = options.some((o) => o[3]);
  const id = useId();
  return (
    <fieldset className="flex flex-col gap-2">
      <legend className="mb-2 font-medium text-body">{label}</legend>
      <RadioGroup
        aria-label={label}
        value={value}
        onValueChange={(v) => onChange(v as T)}
        className={
          cards ? "grid grid-cols-1 gap-2 sm:grid-cols-3" : "flex flex-wrap gap-x-4 gap-y-2"
        }
        disabled={disabled}
      >
        {options.map(([v, text, off, help]) =>
          cards ? (
            <Label
              key={v}
              className="flex cursor-pointer flex-col items-start gap-1 rounded-xl border p-3 font-normal hover:bg-muted/60 has-data-checked:border-brand has-data-checked:bg-brand-subtle"
            >
              <span className="flex items-center gap-2 font-medium text-body">
                <Radio
                  value={v}
                  disabled={off}
                  aria-describedby={help ? `${id}-${v}` : undefined}
                />
                {text}
              </span>
              {help && (
                // described, not part of the radio's name
                <span id={`${id}-${v}`} aria-hidden className="text-meta text-muted-foreground">
                  {help}
                </span>
              )}
            </Label>
          ) : (
            <Label key={v} className="flex items-center gap-2">
              <Radio value={v} disabled={off} />
              {text}
            </Label>
          ),
        )}
      </RadioGroup>
    </fieldset>
  );
}

function SurfacePicker({
  value,
  onChange,
  disabled,
}: {
  value: string[];
  onChange: (v: string[]) => void;
  disabled?: boolean;
}) {
  return (
    <Field>
      <FieldLabel>{t("keys.surfaces")}</FieldLabel>
      <Picker
        multiple
        label={t("keys.surfaces")}
        options={SURFACES.map((s) => ({ value: s, label: surfaceLabel(s) }))}
        value={value}
        disabled={disabled}
        onChange={onChange}
      />
      <p className="text-meta text-muted-foreground">{t("keys.surfaces_help")}</p>
    </Field>
  );
}

function FormError({ error }: { error: unknown }) {
  if (!error) return null;
  const violations =
    error instanceof ApiError && Array.isArray(error.details.violations)
      ? (error.details.violations as string[])
      : [];
  const fields =
    error instanceof ApiError && Array.isArray(error.details.errors)
      ? (error.details.errors as { path: string; message: string }[])
      : [];
  return (
    <Alert variant="error">
      <TriangleAlert aria-hidden />
      <AlertTitle>{errorMessage(error)}</AlertTitle>
      {(violations.length > 0 || fields.length > 0) && (
        <AlertDescription>
          <ul className="list-disc ps-4">
            {violations.map((v) => (
              <li key={v}>{v}</li>
            ))}
            {fields.map((f) => (
              <li key={f.path}>
                {f.path}: {f.message}
              </li>
            ))}
          </ul>
        </AlertDescription>
      )}
    </Alert>
  );
}

// --- the list ---------------------------------------------------------------------------------------------------

type Dialogs =
  | { kind: "create" }
  | { kind: "token"; key: ApiKey; rotated?: boolean }
  | { kind: "rotate"; key: ApiKey }
  | { kind: "revoke"; key: ApiKey }
  | { kind: "detail"; key: ApiKey; tab?: string }
  | null;

const ORG_KINDS = ["sat", "sk", "pk"] as const;

const DAY = 86_400_000;

/** The list's headline numbers (OXU-339): live keys, live keys expiring within 30 days, live keys idle 30 days. */
export function keyStats(keys: ApiKey[], now = Date.now()) {
  const live = keys.filter((k) => keyState(k, now) === "active");
  return {
    active: live.length,
    expiring: live.filter((k) => k.expires_at && Date.parse(k.expires_at) - now < 30 * DAY).length,
    idle: live.filter((k) => !k.last_used_at || now - Date.parse(k.last_used_at) > 30 * DAY).length,
  };
}

export function KeysManager({ scope }: { scope: KeysScope }) {
  const api = useApi();
  const [filter, setFilter] = useState<string>("all");
  const [revoked, setRevoked] = useState(false);
  const [dialog, setDialog] = useState<Dialogs>(null);

  const input: OpInput = {
    org_id: scope.org.id,
    ...(scope.mode === "account"
      ? { kind: "pat", member_id: scope.memberId }
      : filter !== "all"
        ? { kind: filter }
        : {}),
    ...(revoked ? { include_revoked: true } : {}),
  };
  const q = useInfiniteQuery({
    queryKey: ["keys.list", input],
    queryFn: ({ pageParam, signal }) =>
      api.op<{ keys: ApiKey[]; next: string | null }>(
        "keys.list",
        pageParam ? { ...input, after: pageParam } : input,
        { signal },
      ),
    initialPageParam: null as string | null,
    getNextPageParam: (p) => p.next,
  });
  const keys = q.data?.pages.flatMap((p) => p.keys) ?? [];
  const rotatedFrom = new Set(keys.map((k) => k.rotated_from).filter(Boolean));
  const stats = keyStats(keys);
  const newLabel = scope.mode === "org" ? t("keys.new_key") : t("keys.new_token");

  const columns: Column<ApiKey>[] = [
    {
      id: "name",
      header: t("keys.name"),
      title: (k) => k.description ?? k.name,
      className: "min-w-52",
      cell: (k) => (
        <span className="flex min-w-0 flex-col">
          <button
            type="button"
            className="max-w-full truncate rounded-sm text-start outline-none hover:underline focus-visible:ring-2 focus-visible:ring-ring"
            onClick={() => setDialog({ kind: "detail", key: k })}
          >
            {k.name}
          </button>
          <span className="truncate font-normal text-meta text-muted-foreground">
            {scope.mode === "org" && <>{kindLabel(k.kind)} · </>}
            <span className="font-mono">{k.display_prefix}…</span>
          </span>
        </span>
      ),
    },
    {
      id: "state",
      header: t("keys.state"),
      cell: (k) => <KeyStateBadges k={k} rotated={rotatedFrom.has(k.id)} />,
    },
    {
      id: "access",
      header: t("keys.access"),
      className: "min-w-56 max-w-72",
      cell: (k) => <AccessSummary k={k} org={scope.org} />,
    },
    {
      id: "expires",
      header: t("keys.expires"),
      cell: (k) =>
        k.expires_at ? (
          <time dateTime={k.expires_at} title={formatDateTime(k.expires_at)}>
            {formatDay(k.expires_at)}
          </time>
        ) : (
          <span className="text-muted-foreground">{t("keys.never")}</span>
        ),
    },
    {
      id: "last_used",
      header: t("keys.last_used"),
      cell: (k) =>
        k.last_used_at ? (
          <span className="flex flex-col">
            <Ago at={k.last_used_at} />
            {k.last_used_ip && (
              <span className="font-mono text-meta text-muted-foreground">{k.last_used_ip}</span>
            )}
            {k.last_deprecated_op && k.last_deprecated_call_at && (
              <StatusBadge
                tone="warning"
                className="mt-1 self-start"
                title={t("keys.deprecated_help", {
                  op: k.last_deprecated_op,
                  at: formatDateTime(k.last_deprecated_call_at),
                })}
                label={t("keys.deprecated_call", { op: k.last_deprecated_op })}
              />
            )}
          </span>
        ) : (
          <span className="text-muted-foreground">{t("keys.never_used")}</span>
        ),
    },
    {
      id: "actions",
      header: <span className="sr-only">{t("security.actions")}</span>,
      label: t("security.actions"),
      hideable: false,
      sticky: true,
      className: "w-10",
      cell: (k) => <KeyMenu k={k} scope={scope} open={setDialog} />,
    },
  ];

  return (
    <div className="flex flex-col gap-6">
      {keys.length > 0 && (
        <KpiStrip label={t("keys.summary")}>
          <KpiCard
            delta={false}
            label={t("keys.stat_active")}
            value={stats.active}
            footer={<KpiHint>{t("keys.stat_active_hint", { n: keys.length })}</KpiHint>}
          />
          <KpiCard
            delta={false}
            label={t("keys.stat_expiring")}
            value={stats.expiring}
            footer={<KpiHint>{t("keys.stat_expiring_hint")}</KpiHint>}
          />
          <KpiCard
            delta={false}
            label={t("keys.stat_idle")}
            value={stats.idle}
            footer={<KpiHint>{t("keys.stat_idle_hint")}</KpiHint>}
          />
        </KpiStrip>
      )}
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id={`keys-${scope.mode}`}
          label={scope.mode === "org" ? t("keys.title") : t("keys.tokens_title")}
          columns={columns}
          rows={q.data ? keys : undefined}
          loading={q.isPending}
          rowKey={(k) => k.id}
          onOpen={(k) => setDialog({ kind: "detail", key: k })}
          toolbar={
            <>
              {scope.mode === "org" && (
                <Tabs value={filter} onValueChange={(v) => setFilter(String(v))}>
                  <TabsList aria-label={t("keys.filter")}>
                    <TabsTab value="all">{t("keys.filter_all")}</TabsTab>
                    {[...ORG_KINDS, "pat" as const].map((k) => (
                      <TabsTab key={k} value={k}>
                        {kindLabel(k)}
                      </TabsTab>
                    ))}
                  </TabsList>
                </Tabs>
              )}
              <Label className="flex items-center gap-2 text-body text-muted-foreground">
                <Switch checked={revoked} onCheckedChange={setRevoked} />
                {t("keys.show_revoked")}
              </Label>
              {scope.canWrite && (
                <Button className="ms-auto" onClick={() => setDialog({ kind: "create" })}>
                  <Plus aria-hidden />
                  {newLabel}
                </Button>
              )}
            </>
          }
          empty={
            <EmptyState
              icon={<KeyRound aria-hidden />}
              title={scope.mode === "org" ? t("keys.empty") : t("keys.empty_tokens")}
              description={t("keys.empty_body")}
            />
          }
          footer={
            q.hasNextPage && (
              <div>
                <Button
                  variant="outline"
                  size="sm"
                  loading={q.isFetchingNextPage}
                  onClick={() => q.fetchNextPage()}
                >
                  {t("keys.load_more")}
                </Button>
              </div>
            )
          }
        />
      )}

      {dialog?.kind === "create" && (
        <CreateDialog
          scope={scope}
          onClose={() => setDialog(null)}
          onCreated={(key) => setDialog({ kind: "token", key })}
        />
      )}
      {dialog?.kind === "token" && (
        <TokenDialog
          k={dialog.key}
          rotated={dialog.rotated}
          org={scope.org}
          onClose={() => setDialog(null)}
        />
      )}
      {dialog?.kind === "rotate" && (
        <RotateDialog
          k={dialog.key}
          onClose={() => setDialog(null)}
          onRotated={(key) => setDialog({ kind: "token", key, rotated: true })}
        />
      )}
      {dialog?.kind === "revoke" && <RevokeDialog k={dialog.key} onClose={() => setDialog(null)} />}
      {dialog?.kind === "detail" && (
        <DetailDialog
          k={keys.find((x) => x.id === dialog.key.id) ?? dialog.key}
          scope={scope}
          tab={dialog.tab}
          rotated={rotatedFrom.has(dialog.key.id)}
          open={setDialog}
          onClose={() => setDialog(null)}
        />
      )}
    </div>
  );
}

const KpiHint = ({ children }: { children: ReactNode }) => (
  <span className="truncate text-meta text-muted-foreground">{children}</span>
);

const formatDay = (iso: string) =>
  new Date(iso).toLocaleDateString(undefined, { year: "numeric", month: "short", day: "numeric" });

function KeyStateBadges({ k, rotated }: { k: ApiKey; rotated: boolean }) {
  const state = keyState(k);
  return (
    <span className="flex flex-wrap gap-1">
      {state === "revoked" ? (
        <StatusBadge status="revoked" tone="error" label={t("keys.revoked")} />
      ) : state === "expired" ? (
        <StatusBadge status="expired" tone="neutral" label={t("keys.expired")} />
      ) : rotated ? (
        <StatusBadge status="rotating" tone="info" label={t("keys.rotating")} />
      ) : (
        <StatusBadge status="active" label={t("keys.active")} />
      )}
      {k.exceeds_creator && (
        <StatusBadge tone="warning" label={t("keys.exceeds")} title={t("keys.exceeds_help")} />
      )}
    </span>
  );
}

function AccessSummary({ k, org }: { k: ApiKey; org: MeOrg }) {
  const env = org.projects
    .flatMap((p) => p.environments.map((e) => ({ p, e })))
    .find((x) => x.e.id === k.env_id);
  return (
    <span className="flex min-w-0 flex-col text-meta">
      {/* one line (environment, first grant, "+n more"); the detail sheet lists every grant */}
      <span
        className="truncate"
        title={k.grants?.map((g) => grantLabel(g, org)).join(", ") || undefined}
      >
        {env && (
          <span className="text-foreground">
            {env.p.name} · {env.e.name}
            {" · "}
          </span>
        )}
        {k.grants?.[0] ? (
          <>
            <span className="text-foreground">{grantLabel(k.grants[0], org)}</span>
            {k.grants.length > 1 && (
              <span className="ms-1.5 text-muted-foreground">
                {t("keys.more_grants", { n: k.grants.length - 1 })}
              </span>
            )}
          </>
        ) : (
          <span className="text-muted-foreground">
            {k.kind === "pat" ? t("keys.member_roles") : t("keys.unrestricted")}
          </span>
        )}
      </span>
      <span className="truncate text-muted-foreground">
        {k.surfaces.map(surfaceLabel).join(", ")}
        {k.ip_allow.length > 0 && ` · ${t("keys.ip_count", { n: k.ip_allow.length })}`}
      </span>
    </span>
  );
}

function KeyMenu({ k, scope, open }: { k: ApiKey; scope: KeysScope; open: (d: Dialogs) => void }) {
  const live = keyState(k) === "active";
  return (
    <Menu>
      <MenuTrigger
        render={
          <Button
            variant="ghost"
            size="icon-sm"
            aria-label={t("keys.actions_for", { name: k.name })}
          />
        }
      >
        <MoreHorizontal aria-hidden />
      </MenuTrigger>
      <MenuPopup align="end">
        <MenuItem onClick={() => open({ kind: "detail", key: k })}>{t("keys.details")}</MenuItem>
        <MenuItem onClick={() => open({ kind: "detail", key: k, tab: "usage" })}>
          {t("keys.usage")}
        </MenuItem>
        <MenuItem onClick={() => open({ kind: "detail", key: k, tab: "audit" })}>
          {t("keys.audit")}
        </MenuItem>
        {scope.canWrite && live && ["pk", "sk", "sat", "pat"].includes(k.kind) && (
          <MenuItem onClick={() => open({ kind: "rotate", key: k })}>{t("keys.rotate")}</MenuItem>
        )}
        {scope.canWrite && !k.revoked_at && (
          <MenuItem variant="destructive" onClick={() => open({ kind: "revoke", key: k })}>
            {t("keys.revoke")}
          </MenuItem>
        )}
      </MenuPopup>
    </Menu>
  );
}

// --- create -----------------------------------------------------------------------------------------------------

function EnvPicker({
  org,
  value,
  onChange,
  label,
  optional,
}: {
  org: MeOrg;
  value: string;
  onChange: (v: string) => void;
  label: string;
  optional?: boolean;
}) {
  const items = [
    ...(optional ? [{ value: "", label: t("keys.org_level") }] : []),
    ...org.projects.flatMap((p) =>
      p.environments.map((e) => ({ value: e.id, label: `${p.name} · ${e.name}` })),
    ),
  ];
  return (
    <Field>
      <FieldLabel>{label}</FieldLabel>
      <Picker
        label={label}
        placeholder={t("keys.choose_env")}
        options={items}
        value={value || (optional ? "" : null)}
        onChange={(v) => onChange(v ?? "")}
      />
    </Field>
  );
}

function CreateDialog({
  scope,
  onClose,
  onCreated,
}: {
  scope: KeysScope;
  onClose: () => void;
  onCreated: (k: ApiKey) => void;
}) {
  const pat = scope.mode === "account";
  const [kind, setKind] = useState<KeyKind>(pat ? "pat" : "sat");
  const [envId, setEnvId] = useState("");
  const [rows, setRows] = useState<GrantRow[]>([emptyRow()]);
  const [surfaces, setSurfaces] = useState<string[]>([...SURFACES]);
  const [expiry, setExpiry] = useState<ExpiryChoice>("90");
  const [custom, setCustom] = useState("");
  const [localError, setLocalError] = useState<string | null>(null);
  const create = useOpMutation<ApiKey>("keys.create", { onSuccess: (k) => onCreated(k) });
  const envKey = kind === "sk" || kind === "pk";
  const restricted = kind !== "pk";

  function submit(e: FormEvent<HTMLFormElement>) {
    e.preventDefault();
    const f = new FormData(e.currentTarget);
    const grants = rowsToGrants(rows, scope.org);
    setLocalError(null);
    const problem = restricted ? matrixProblem(rows) : null;
    if (problem) return setLocalError(problem);
    if (kind === "sat" && grants.length === 0) return setLocalError(t("keys.sat_needs_grants"));
    if (envKey && !envId) return setLocalError(t("keys.needs_env"));
    if (expiry === "custom" && !custom) return setLocalError(t("keys.needs_date"));
    const expires = expiresAt(expiry, custom);
    const description = String(f.get("description") ?? "").trim();
    const ips = parseList(String(f.get("ip_allow") ?? ""));
    create.mutate({
      org_id: scope.org.id,
      kind,
      name: String(f.get("name")).trim(),
      ...(description ? { description } : {}),
      ...(envKey ? { env_id: envId } : {}),
      ...(restricted && grants.length ? { grants } : {}),
      ...(restricted && ips.length ? { ip_allow: ips } : {}),
      ...(restricted ? { surfaces } : {}),
      ...(expires ? { expires_at: expires } : {}),
    });
  }

  return (
    <Sheet open onOpenChange={(o) => !o && onClose()} disablePointerDismissal>
      <SheetPopup className="[--sheet-w:56rem]">
        <form onSubmit={submit} className="flex min-h-0 flex-1 flex-col">
          <SheetHeader>
            <SheetTitle>{pat ? t("keys.new_token") : t("keys.new_key")}</SheetTitle>
            <SheetDescription>
              {pat ? t("keys.new_token_body") : t("keys.new_key_body")}
            </SheetDescription>
          </SheetHeader>
          <SheetBody className="flex flex-col gap-6">
            {!pat && (
              <Choice
                label={t("keys.kind_col")}
                value={kind}
                onChange={(k) => {
                  setKind(k);
                  // a pk ships inside client apps: an expiry would break every installed copy
                  setExpiry(k === "pk" ? "never" : "90");
                }}
                options={ORG_KINDS.map((k): [KeyKind, string, boolean, string] => [
                  k,
                  kindLabel(k),
                  false,
                  t(`keys.kind_help.${k}` as MessageKey),
                ])}
              />
            )}
            <Field>
              <FieldLabel>{t("keys.name")}</FieldLabel>
              <Input name="name" required maxLength={200} autoFocus />
            </Field>
            {envKey && (
              <EnvPicker org={scope.org} value={envId} onChange={setEnvId} label={t("keys.env")} />
            )}
            {restricted && (
              <GrantEditor
                org={scope.org}
                rows={rows}
                onChange={setRows}
                presets={grantPresets(kind)}
                empty={t(`keys.can_none.${kind}` as MessageKey)}
                capped={pat}
              />
            )}
            <ExpiryPicker
              value={expiry}
              onChange={setExpiry}
              custom={custom}
              onCustom={setCustom}
              mustExpire={pat}
            />
            <OptionalFields>
              <OptionalField label={t("keys.description")}>
                <Field>
                  <FieldLabel>{t("keys.description")}</FieldLabel>
                  <Input name="description" maxLength={2000} />
                </Field>
              </OptionalField>
              {restricted && (
                <OptionalField label={t("keys.ip_allow")}>
                  <Field>
                    <FieldLabel>{t("keys.ip_allow")}</FieldLabel>
                    <Textarea name="ip_allow" rows={3} placeholder="203.0.113.0/24" />
                    <FieldDescription>{t("keys.ip_allow_help")}</FieldDescription>
                  </Field>
                </OptionalField>
              )}
              {restricted && (
                <OptionalField label={t("keys.surfaces")}>
                  <SurfacePicker value={surfaces} onChange={setSurfaces} />
                </OptionalField>
              )}
            </OptionalFields>
            {localError && (
              <p role="alert" className="text-body text-destructive-foreground">
                {localError}
              </p>
            )}
            <FormError error={create.error} />
          </SheetBody>
          <SheetFooter>
            <Button variant="ghost" onClick={onClose}>
              {t("common.cancel")}
            </Button>
            <Button type="submit" loading={create.isPending}>
              {t("keys.create")}
            </Button>
          </SheetFooter>
        </form>
      </SheetPopup>
    </Sheet>
  );
}

const preset = (subject: string): GrantRow => ({ ...emptyRow(), subject, all: true });

/** The create sheet's grant presets; "full access" is no grant at all where the kind allows that. */
function grantPresets(kind: KeyKind) {
  return [
    { label: t("keys.preset_read"), rows: [preset("role:viewer")] },
    { label: t("keys.preset_deploy"), rows: [preset("perm:scripts:deploy")] },
    {
      label: kind === "pat" ? t("keys.preset_full_me") : t("keys.preset_full"),
      rows: kind === "sat" ? [preset("role:admin")] : [],
    },
  ];
}

/** `YYYY-MM-DD` of `now` plus `days`, UTC. */
const dayAfter = (days: number, now = Date.now()) =>
  new Date(now + days * 86_400_000).toISOString().slice(0, 10);

/**
 * Expires: a segmented control plus a date input for "Date". A kind that must expire (a personal token, 1 year
 * at most: keys.create, R-19) offers no "Never" and no date past the limit.
 */
function ExpiryPicker({
  value,
  onChange,
  custom,
  onCustom,
  mustExpire,
}: {
  value: ExpiryChoice;
  onChange: (v: ExpiryChoice) => void;
  custom: string;
  onCustom: (v: string) => void;
  mustExpire: boolean;
}) {
  const options: [ExpiryChoice, string][] = [
    ["30", t("keys.days", { n: 30 })],
    ["90", t("keys.days", { n: 90 })],
    ["365", t("keys.one_year")],
    ["custom", t("keys.custom_date")],
    ...(mustExpire ? [] : [["never", t("keys.never")] as [ExpiryChoice, string]]),
  ];
  return (
    <div className="flex flex-col gap-2">
      <span className="font-medium text-body">{t("keys.expiry")}</span>
      <div className="flex flex-wrap items-center gap-3">
        <SegmentedControl aria-label={t("keys.expiry")} size="lg">
          {options.map(([v, label]) => (
            <SegmentedControlItem
              key={v}
              aria-pressed={value === v}
              data-pressed={value === v ? "" : undefined}
              onClick={() => onChange(v)}
            >
              {label}
            </SegmentedControlItem>
          ))}
        </SegmentedControl>
        {value === "custom" && (
          <Input
            type="date"
            aria-label={t("keys.expiry_date")}
            className="w-40"
            value={custom}
            onChange={(e) => onCustom(e.target.value)}
            min={dayAfter(1)}
            // the date ends 23:59:59 UTC: one day short of the limit keeps it within a year
            max={mustExpire ? dayAfter(364) : undefined}
          />
        )}
      </div>
      {value === "never" && (
        <p className="text-meta text-muted-foreground">{t("keys.never_help")}</p>
      )}
    </div>
  );
}

// --- token, rotate, revoke --------------------------------------------------------------------------------------

function TokenDialog({
  k,
  rotated,
  org,
  onClose,
}: {
  k: ApiKey;
  rotated?: boolean;
  org: MeOrg;
  onClose: () => void;
}) {
  const token = k.token ?? "";
  const origin = typeof location === "undefined" ? "" : location.origin;
  async function copy() {
    try {
      await navigator.clipboard.writeText(token);
      toast.success(t("keys.copied"));
    } catch {
      toast.error(new Error(t("keys.copy_failed")));
    }
  }
  return (
    // the only copy of the token: neither a backdrop click nor Esc closes it, only Done
    <Dialog open disablePointerDismissal>
      <DialogPopup className="max-w-2xl" showCloseButton={false}>
        <DialogHeader>
          <DialogTitle>
            {rotated
              ? t("keys.rotated_title")
              : k.kind === "pat"
                ? t("keys.created_title_pat")
                : t("keys.created_title")}
          </DialogTitle>
          <DialogDescription>{t("keys.token_once")}</DialogDescription>
        </DialogHeader>
        <DialogPanel className="flex flex-col gap-4">
          <Field>
            <FieldLabel>{t("keys.token")}</FieldLabel>
            <div className="flex w-full gap-2">
              <Input
                readOnly
                value={token}
                className="font-mono"
                onFocus={(e) => e.target.select()}
              />
              <Button variant="outline" onClick={copy} aria-label={t("keys.copy")}>
                <Copy aria-hidden />
                {t("keys.copy")}
              </Button>
            </div>
          </Field>
          <div className="flex flex-col gap-2 text-body">
            <h3 className="text-section">{t("keys.how_to_use")}</h3>
            {k.surfaces.includes("rest") && ["sat", "pat"].includes(k.kind) && (
              <code className="block break-all rounded-lg border bg-muted/50 p-2.5 font-mono text-mono">
                curl -H "Authorization: Bearer {token}" {origin}/api/v1/orgs/{org.id}/keys
              </code>
            )}
            {k.surfaces.includes("git") && ["sat", "pat"].includes(k.kind) && (
              <code className="block break-all rounded-lg border bg-muted/50 p-2.5 font-mono text-mono">
                git clone {origin.replace("://", `://token:${token}@`)}/{org.slug}
                /&lt;project&gt;.git
              </code>
            )}
            {k.surfaces.includes("mcp") && ["sat", "pat"].includes(k.kind) && (
              <p className="text-meta text-muted-foreground">{t("keys.mcp_help")}</p>
            )}
          </div>
        </DialogPanel>
        <DialogFooter>
          <Button onClick={onClose}>{t("keys.done")}</Button>
        </DialogFooter>
      </DialogPopup>
    </Dialog>
  );
}

const GRACES: [string, MessageKey][] = [
  ["0", "keys.grace_now"],
  ["3600", "keys.grace_hour"],
  ["86400", "keys.grace_day"],
  ["604800", "keys.grace_week"],
  ["2592000", "keys.grace_month"],
];

function RotateDialog({
  k,
  onClose,
  onRotated,
}: {
  k: ApiKey;
  onClose: () => void;
  onRotated: (k: ApiKey) => void;
}) {
  const [grace, setGrace] = useState("86400");
  const rotate = useOpMutation<ApiKey>("keys.rotate", { onSuccess: (n) => onRotated(n) });
  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup>
        <DialogHeader>
          <DialogTitle className="[overflow-wrap:anywhere]">
            {t("keys.rotate_title", { name: k.name })}
          </DialogTitle>
          <DialogDescription>{t("keys.rotate_body")}</DialogDescription>
        </DialogHeader>
        <DialogPanel className="flex flex-col gap-4">
          <Choice
            label={t("keys.grace")}
            value={grace}
            onChange={setGrace}
            options={GRACES.map(([v, m]): [string, string] => [v, t(m)])}
          />
          <FormError error={rotate.error} />
        </DialogPanel>
        <DialogFooter>
          <Button variant="outline" onClick={onClose}>
            {t("common.cancel")}
          </Button>
          <Button
            loading={rotate.isPending}
            onClick={() =>
              rotate.mutate({ org_id: k.org_id, key_id: k.id, grace_s: Number(grace) })
            }
          >
            {t("keys.rotate")}
          </Button>
        </DialogFooter>
      </DialogPopup>
    </Dialog>
  );
}

function RevokeDialog({ k, onClose }: { k: ApiKey; onClose: () => void }) {
  const revoke = useOpMutation<ApiKey>("keys.revoke", {
    onSuccess: () => {
      toast.success(t("keys.revoked_toast", { name: k.name }));
      onClose();
    },
    onError: (e) => toast.error(e),
  });
  return (
    <AlertDialog open onOpenChange={(o) => !o && onClose()}>
      <AlertDialogPopup>
        <AlertDialogHeader>
          <AlertDialogTitle className="[overflow-wrap:anywhere]">
            {t("keys.revoke_title", { name: k.name })}
          </AlertDialogTitle>
          <AlertDialogDescription>{t("keys.revoke_body")}</AlertDialogDescription>
        </AlertDialogHeader>
        <AlertDialogFooter>
          <AlertDialogClose render={<Button variant="outline" />}>
            {t("common.cancel")}
          </AlertDialogClose>
          <Button
            variant="destructive"
            loading={revoke.isPending}
            onClick={() => revoke.mutate({ org_id: k.org_id, key_id: k.id })}
          >
            {t("keys.revoke")}
          </Button>
        </AlertDialogFooter>
      </AlertDialogPopup>
    </AlertDialog>
  );
}

// --- detail: settings, usage, audit, check ----------------------------------------------------------------------

function DetailDialog({
  k,
  scope,
  tab,
  rotated,
  open,
  onClose,
}: {
  k: ApiKey;
  scope: KeysScope;
  tab?: string;
  rotated: boolean;
  open: (d: Dialogs) => void;
  onClose: () => void;
}) {
  const live = keyState(k) === "active";
  return (
    <Sheet open onOpenChange={(o) => !o && onClose()}>
      <SheetPopup className="[--sheet-w:56rem]">
        <SheetHeader className="gap-2">
          <SheetTitle className="[overflow-wrap:anywhere]">{k.name}</SheetTitle>
          <SheetDescription className="flex flex-wrap items-center gap-x-3 gap-y-1">
            <KeyStateBadges k={k} rotated={rotated} />
            <span className="font-mono">{k.display_prefix}…</span>
            <span>{kindLabel(k.kind)}</span>
            <span>{t("keys.created_at", { at: formatDateTime(k.created_at) })}</span>
            <span>
              {k.expires_at
                ? t("keys.expires_at", { at: formatDateTime(k.expires_at) })
                : t("keys.never_expires")}
            </span>
          </SheetDescription>
          {scope.canWrite && !k.revoked_at && (
            <div className="flex gap-2 pt-1">
              {live && ["pk", "sk", "sat", "pat"].includes(k.kind) && (
                <Button
                  size="sm"
                  variant="outline"
                  onClick={() => open({ kind: "rotate", key: k })}
                >
                  {t("keys.rotate")}
                </Button>
              )}
              <Button
                size="sm"
                variant="destructive-outline"
                onClick={() => open({ kind: "revoke", key: k })}
              >
                {t("keys.revoke")}
              </Button>
            </div>
          )}
        </SheetHeader>
        <SheetBody>
          {k.exceeds_creator && (
            <Alert variant="warning" className="mb-4">
              <TriangleAlert aria-hidden />
              <AlertTitle>{t("keys.exceeds")}</AlertTitle>
              <AlertDescription>{t("keys.exceeds_help")}</AlertDescription>
            </Alert>
          )}
          <Tabs defaultValue={tab ?? "settings"} className="gap-4">
            <TabsList variant="underline">
              <TabsTab value="settings">{t("keys.settings")}</TabsTab>
              <TabsTab value="usage">{t("keys.usage")}</TabsTab>
              <TabsTab value="audit">{t("keys.audit")}</TabsTab>
              <TabsTab value="check">{t("keys.check")}</TabsTab>
            </TabsList>
            <TabsPanel value="settings">
              <SettingsPanel k={k} scope={scope} />
            </TabsPanel>
            <TabsPanel value="usage">
              <UsagePanel k={k} />
            </TabsPanel>
            <TabsPanel value="audit">
              <AuditPanel k={k} />
            </TabsPanel>
            <TabsPanel value="check">
              <CheckPanel k={k} org={scope.org} />
            </TabsPanel>
          </Tabs>
        </SheetBody>
      </SheetPopup>
    </Sheet>
  );
}

const same = (a: unknown, b: unknown) => JSON.stringify(a) === JSON.stringify(b);

function SettingsPanel({ k, scope }: { k: ApiKey; scope: KeysScope }) {
  const restricted = ["sat", "sk", "pat"].includes(k.kind);
  const editable = scope.canWrite && keyState(k) === "active";
  const [name, setName] = useState(k.name);
  const [description, setDescription] = useState(k.description ?? "");
  const [ips, setIps] = useState(k.ip_allow.join("\n"));
  const [surfaces, setSurfaces] = useState<string[]>(k.surfaces);
  const [rows, setRows] = useState<GrantRow[]>(() => grantsToRows(k.grants));
  const [grantsDirty, setGrantsDirty] = useState(false);
  // a legacy sat cannot gain grants; API-made grants the matrix cannot show are left alone
  const grantsLock =
    k.kind === "sat" && k.grants === null
      ? "keys.grants_legacy"
      : k.grants !== null && !fitsMatrix(k.grants, scope.org)
        ? "keys.grants_unfit"
        : null;
  const [localError, setLocalError] = useState<string | null>(null);
  const update = useOpMutation<ApiKey>("keys.update", {
    onSuccess: () => toast.success(t("keys.saved")),
  });

  function save(e: FormEvent<HTMLFormElement>) {
    e.preventDefault();
    const grants = rowsToGrants(rows, scope.org);
    const ipList = parseList(ips);
    const sendGrants = restricted && grantsDirty && !sameGrants(grants, k.grants);
    setLocalError(null);
    if (sendGrants) {
      const problem = matrixProblem(rows);
      if (problem) return setLocalError(problem);
      if (grants.length === 0) return setLocalError(t("keys.grants_cant_clear"));
    }
    const patch: OpInput = {
      ...(name.trim() !== k.name ? { name: name.trim() } : {}),
      ...(description.trim() !== (k.description ?? "") ? { description: description.trim() } : {}),
      ...(restricted && !same(ipList, k.ip_allow) ? { ip_allow: ipList } : {}),
      ...(restricted && !same([...surfaces].sort(), [...k.surfaces].sort()) ? { surfaces } : {}),
      ...(sendGrants ? { grants } : {}),
    };
    if (Object.keys(patch).length === 0) return toast.success(t("keys.no_changes"));
    update.mutate({ org_id: k.org_id, key_id: k.id, ...patch });
  }

  return (
    <form onSubmit={save} className="flex flex-col gap-5">
      <fieldset disabled={!editable} className="contents">
        <Field>
          <FieldLabel>{t("keys.name")}</FieldLabel>
          <Input value={name} onChange={(e) => setName(e.target.value)} required maxLength={200} />
        </Field>
        {restricted && (
          <div className="flex flex-col gap-2">
            <GrantEditor
              org={scope.org}
              rows={rows}
              onChange={(r) => {
                setRows(r);
                setGrantsDirty(true);
              }}
              disabled={!editable || grantsLock !== null}
              empty={
                k.grants === null && k.kind !== "pat"
                  ? t("keys.grants_none")
                  : t(`keys.can_none.${k.kind}` as MessageKey)
              }
              capped={k.kind === "pat"}
            />
            {(grantsLock || k.grants) && (
              <p className="text-meta text-muted-foreground">
                {grantsLock ? t(grantsLock) : t("keys.grants_shrink")}
              </p>
            )}
          </div>
        )}
        <OptionalFields>
          <OptionalField label={t("keys.description")} set={!!k.description}>
            <Field>
              <FieldLabel>{t("keys.description")}</FieldLabel>
              <Input value={description} onChange={(e) => setDescription(e.target.value)} />
            </Field>
          </OptionalField>
          {restricted && (
            <OptionalField label={t("keys.ip_allow")} set={k.ip_allow.length > 0}>
              <Field>
                <FieldLabel>{t("keys.ip_allow")}</FieldLabel>
                <Textarea value={ips} onChange={(e) => setIps(e.target.value)} rows={3} />
                <FieldDescription>{t("keys.ip_allow_help")}</FieldDescription>
              </Field>
            </OptionalField>
          )}
          {restricted && (
            <OptionalField label={t("keys.surfaces")} set={k.surfaces.length < SURFACES.length}>
              <SurfacePicker value={surfaces} onChange={setSurfaces} disabled={!editable} />
            </OptionalField>
          )}
        </OptionalFields>
      </fieldset>
      <dl className="grid grid-cols-[max-content_1fr] gap-x-6 gap-y-2 rounded-xl border bg-muted/30 p-3 text-body">
        <dt className="text-muted-foreground">{t("keys.id")}</dt>
        <dd className="min-w-0">
          <CopyValue value={k.id} label={t("keys.id")} />
        </dd>
        {k.family_id && (
          <>
            <dt className="text-muted-foreground">{t("keys.family")}</dt>
            <dd className="min-w-0">
              <CopyValue value={k.family_id} label={t("keys.family")} />
            </dd>
          </>
        )}
        {k.rotated_from && (
          <>
            <dt className="text-muted-foreground">{t("keys.rotated_from")}</dt>
            <dd className="font-mono">{k.rotated_from}</dd>
          </>
        )}
        {k.revoked_at && (
          <>
            <dt className="text-muted-foreground">{t("keys.revoked")}</dt>
            <dd>{formatDateTime(k.revoked_at)}</dd>
          </>
        )}
      </dl>
      {localError && (
        <p role="alert" className="text-body text-destructive-foreground">
          {localError}
        </p>
      )}
      <FormError error={update.error} />
      {editable && (
        <div>
          <Button type="submit" loading={update.isPending}>
            {t("keys.save")}
          </Button>
        </div>
      )}
    </form>
  );
}

const WINDOWS: [string, MessageKey][] = [
  ["1", "keys.window_day"],
  ["7", "keys.window_week"],
  ["30", "keys.window_month"],
  ["90", "keys.window_quarter"],
];

function UsagePanel({ k }: { k: ApiKey }) {
  const api = useApi();
  const [days, setDays] = useState("7");
  const [family, setFamily] = useState(true);
  // rounded to the minute so the query key stays put between renders
  const [since] = useState(() => Math.floor(Date.now() / 60_000) * 60_000);
  const input: OpInput = {
    org_id: k.org_id,
    key_id: k.id,
    since: new Date(since - Number(days) * 86_400_000).toISOString(),
    ...(family ? {} : { family: false }),
  };
  const q = useInfiniteQuery({
    queryKey: ["keys.usage", input],
    queryFn: ({ pageParam, signal }) =>
      api.op<Usage>("keys.usage", pageParam ? { ...input, after: pageParam } : input, { signal }),
    initialPageParam: null as string | null,
    getNextPageParam: (p) => p.next,
  });
  const first = q.data?.pages[0];
  const rows = q.data?.pages.flatMap((p) => p.rows) ?? [];
  const total = first?.summary.total;
  const series = first?.summary.series ?? [];

  const opColumns: Column<UsageCount & { op: string }>[] = [
    { id: "op", header: t("keys.op"), cell: (o) => <span className="font-mono">{o.op}</span> },
    { id: "calls", header: t("keys.calls"), numeric: true, cell: (o) => formatNumber(o.calls) },
    { id: "errors", header: t("keys.errors"), numeric: true, cell: (o) => formatNumber(o.errors) },
  ];
  const rowColumns: Column<UsageRow>[] = [
    { id: "op", header: t("keys.op"), cell: (r) => <span className="font-mono">{r.op}</span> },
    {
      id: "surface",
      header: t("keys.surface"),
      cell: (r) => (r.surface ? surfaceLabel(r.surface) : "—"),
    },
    {
      id: "ip",
      header: t("security.ip"),
      cell: (r) => <span className="font-mono">{r.ip ?? "—"}</span>,
    },
    { id: "calls", header: t("keys.calls"), numeric: true, cell: (r) => formatNumber(r.calls) },
    { id: "errors", header: t("keys.errors"), numeric: true, cell: (r) => formatNumber(r.errors) },
    { id: "last", header: t("keys.last_call"), cell: (r) => <Ago at={r.last_at} /> },
  ];

  return (
    <div className="flex flex-col gap-4">
      <div className="flex flex-wrap items-end justify-between gap-4">
        <Choice
          label={t("keys.window")}
          value={days}
          onChange={setDays}
          options={WINDOWS.map(([v, m]): [string, string] => [v, t(m)])}
        />
        <Label className="flex items-center gap-2 text-body text-muted-foreground">
          <Switch checked={family} onCheckedChange={setFamily} />
          {t("keys.include_family")}
        </Label>
      </div>
      {q.isPending ? (
        <Delayed>
          <KpiStripSkeleton count={3} />
        </Delayed>
      ) : q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : total && total.calls === 0 ? (
        <EmptyState title={t("keys.no_usage")} description={t("keys.usage_lag")} />
      ) : (
        first &&
        total && (
          <>
            <p className="sr-only">
              {t("keys.usage_total", {
                calls: formatNumber(total.calls),
                errors: formatNumber(total.errors),
              })}
            </p>
            <KpiStrip label={t("keys.usage")}>
              <KpiCard
                delta={false}
                label={t("keys.calls")}
                value={total.calls}
                series={series.map((p) => p.calls)}
              />
              <KpiCard
                delta={false}
                label={t("keys.errors")}
                value={total.errors}
                series={series.map((p) => p.errors)}
              />
              <KpiCard
                delta={false}
                label={t("keys.error_rate")}
                value={total.calls ? (total.errors / total.calls) * 100 : 0}
                format={(n) => `${n.toFixed(n < 10 ? 1 : 0)}%`}
              />
            </KpiStrip>
            {first.truncated && (
              <Alert variant="warning">
                <AlertDescription>{t("keys.truncated")}</AlertDescription>
              </Alert>
            )}
            <Panel className="p-3">
              <UsageChart series={series} />
            </Panel>
            <DataGrid
              label={t("keys.by_op")}
              columns={opColumns}
              rows={first.summary.ops}
              rowKey={(o) => o.op}
              controls={false}
            />
            <DataGrid
              id="key-usage-rows"
              label={t("keys.by_op_surface_ip")}
              columns={rowColumns}
              rows={rows}
              rowKey={(r) => `${r.op}|${r.surface}|${r.ip}`}
              footer={
                q.hasNextPage && (
                  <div>
                    <Button
                      variant="outline"
                      size="sm"
                      loading={q.isFetchingNextPage}
                      onClick={() => q.fetchNextPage()}
                    >
                      {t("keys.load_more")}
                    </Button>
                  </div>
                )
              }
            />
            <p className="text-meta text-muted-foreground">{t("keys.usage_lag")}</p>
          </>
        )
      )}
    </div>
  );
}

function AuditPanel({ k }: { k: ApiKey }) {
  const api = useApi();
  const input: OpInput = { org_id: k.org_id, key_id: k.id };
  const q = useInfiniteQuery({
    queryKey: ["keys.audit", input],
    queryFn: ({ pageParam, signal }) =>
      api.op<{ entries: AuditEntry[]; next: string | null }>(
        "keys.audit",
        pageParam ? { ...input, after: pageParam } : input,
        { signal },
      ),
    initialPageParam: null as string | null,
    getNextPageParam: (p) => p.next,
  });
  const entries = q.data?.pages.flatMap((p) => p.entries) ?? [];
  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} className="" />;
  const columns: Column<AuditEntry>[] = [
    { id: "at", header: t("keys.when"), cell: (e) => <Ago at={e.at} /> },
    {
      id: "op",
      header: t("keys.op"),
      title: (e) => e.resource_id ?? undefined,
      cell: (e) => (
        <span className="flex min-w-0 flex-col">
          <span className="truncate font-mono font-normal">{e.op}</span>
          {e.resource_id && (
            <CopyValue
              value={e.resource_id}
              textClassName="font-mono font-normal text-meta text-muted-foreground"
            />
          )}
        </span>
      ),
    },
    {
      id: "actor",
      header: t("keys.actor"),
      title: (e) => e.actor_id,
      cell: (e) => (
        <span className="flex min-w-0 flex-col">
          <span>{e.actor_kind}</span>
          <CopyValue value={e.actor_id} textClassName="font-mono text-meta text-muted-foreground" />
        </span>
      ),
    },
    { id: "via", header: t("keys.surface"), cell: (e) => (e.via ? surfaceLabel(e.via) : "—") },
    {
      id: "ip",
      header: t("security.ip"),
      cell: (e) => <span className="font-mono">{e.ip ?? "—"}</span>,
    },
    {
      id: "request",
      header: t("keys.request"),
      cell: (e) =>
        e.request_id ? <CopyValue value={e.request_id} textClassName="font-mono" /> : "—",
    },
  ];
  return (
    <DataGrid
      id="key-audit"
      label={t("keys.audit")}
      columns={columns}
      rows={q.data ? entries : undefined}
      loading={q.isPending}
      rowKey={(e) => e.id}
      empty={<EmptyState title={t("keys.no_audit")} />}
      footer={
        q.hasNextPage && (
          <div>
            <Button
              variant="outline"
              size="sm"
              loading={q.isFetchingNextPage}
              onClick={() => q.fetchNextPage()}
            >
              {t("keys.load_more")}
            </Button>
          </div>
        )
      }
    />
  );
}

function CheckPanel({ k, org }: { k: ApiKey; org: MeOrg }) {
  const [envId, setEnvId] = useState("");
  const [surface, setSurface] = useState("any");
  const [input, setInput] = useState<OpInput | null>(null);
  const q = useOpQuery<{ allowed: boolean; permission: string; reason: string | null }>(
    "keys.check",
    input ?? {},
    { enabled: input !== null, staleTime: 0 },
  );

  function submit(e: FormEvent<HTMLFormElement>) {
    e.preventDefault();
    const f = new FormData(e.currentTarget);
    const name = String(f.get("name") ?? "").trim();
    const ip = String(f.get("ip") ?? "").trim();
    setInput({
      org_id: k.org_id,
      key_id: k.id,
      op: String(f.get("op")).trim(),
      ...(envId ? { target_env_id: envId } : {}),
      ...(name ? { name } : {}),
      ...(surface !== "any" ? { surface } : {}),
      ...(ip ? { ip } : {}),
    });
  }

  let result: ReactNode = null;
  if (input && q.isError) result = <FormError error={q.error} />;
  else if (input && q.data)
    result = (
      <Alert variant={q.data.allowed ? "success" : "error"}>
        <AlertTitle>
          {q.data.allowed
            ? t("keys.check_allowed", { perm: q.data.permission })
            : t("keys.check_denied", { perm: q.data.permission })}
        </AlertTitle>
        {q.data.reason && <AlertDescription>{q.data.reason}</AlertDescription>}
      </Alert>
    );

  return (
    <form onSubmit={submit} className="flex flex-col gap-4">
      <p className="text-body text-muted-foreground">{t("keys.check_body")}</p>
      <div className="grid grid-cols-1 gap-4 sm:grid-cols-2">
        <Field>
          <FieldLabel>{t("keys.op")}</FieldLabel>
          <Input name="op" required placeholder="flags.update" className="font-mono" />
        </Field>
        <EnvPicker
          org={org}
          value={envId}
          onChange={setEnvId}
          label={t("keys.target_env")}
          optional
        />
        <Field>
          <FieldLabel>{t("keys.check_name")}</FieldLabel>
          <Input name="name" placeholder="checkout-v2" />
        </Field>
        <Field>
          <FieldLabel>{t("keys.check_ip")}</FieldLabel>
          <Input name="ip" placeholder="203.0.113.7" />
        </Field>
      </div>
      <Choice
        label={t("keys.surface")}
        value={surface}
        onChange={setSurface}
        options={[
          ["any", t("keys.surface_any")],
          ...SURFACES.map((s): [string, string] => [s, surfaceLabel(s)]),
        ]}
      />
      {result}
      <div>
        <Button type="submit" loading={input !== null && q.isFetching}>
          {t("keys.check_run")}
        </Button>
      </div>
    </form>
  );
}
