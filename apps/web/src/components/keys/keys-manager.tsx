// API keys and personal tokens (08 §2.5 `/:org/settings/api-keys`, `/account/tokens`; R-19, #146): list, create with
// the grant matrix, show a token once, rotate with grace, revoke, edit restrictions, usage, audit and "would it be
// allowed" checks. Everything goes through the keys.* Ops.
import { useInfiniteQuery } from "@tanstack/react-query";
import { Copy, KeyRound, MoreHorizontal, Plus, TriangleAlert } from "lucide-react";
import { type FormEvent, type ReactNode, useState } from "react";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { QueryError } from "@/components/states";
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
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import {
  Dialog,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import {
  Empty,
  EmptyContent,
  EmptyDescription,
  EmptyHeader,
  EmptyMedia,
  EmptyTitle,
} from "@/components/ui/empty";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { Menu, MenuItem, MenuPopup, MenuTrigger } from "@/components/ui/menu";
import { Radio, RadioGroup } from "@/components/ui/radio-group";
import {
  Select,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { Skeleton } from "@/components/ui/skeleton";
import { Switch } from "@/components/ui/switch";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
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
  options: [T, string, boolean?][];
  onChange: (v: T) => void;
  disabled?: boolean;
}) {
  return (
    <fieldset className="flex flex-col gap-2">
      <legend className="mb-2 font-medium text-sm">{label}</legend>
      <RadioGroup
        aria-label={label}
        value={value}
        onValueChange={(v) => onChange(v as T)}
        className="flex flex-wrap gap-x-4 gap-y-2"
        disabled={disabled}
      >
        {options.map(([v, text, off]) => (
          <Label key={v} className="flex items-center gap-2">
            <Radio value={v} disabled={off} />
            {text}
          </Label>
        ))}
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
    <fieldset className="flex flex-col gap-2">
      <legend className="mb-2 font-medium text-sm">{t("keys.surfaces")}</legend>
      <div className="flex flex-wrap gap-4">
        {SURFACES.map((s) => (
          <Label key={s} className="flex items-center gap-2">
            <Checkbox
              checked={value.includes(s)}
              disabled={disabled}
              onCheckedChange={(c) =>
                onChange(c === true ? [...new Set([...value, s])] : value.filter((x) => x !== s))
              }
            />
            {surfaceLabel(s)}
          </Label>
        ))}
      </div>
      <p className="text-muted-foreground text-xs">{t("keys.surfaces_help")}</p>
    </fieldset>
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

  return (
    <div className="flex flex-col gap-4">
      <div className="flex flex-wrap items-end justify-between gap-4">
        {scope.mode === "org" ? (
          <Choice
            label={t("keys.filter")}
            value={filter}
            onChange={setFilter}
            options={[
              ["all", t("keys.filter_all")],
              ...ORG_KINDS.map((k): [string, string] => [k, kindLabel(k)]),
              ["pat", kindLabel("pat")],
            ]}
          />
        ) : (
          <span />
        )}
        <div className="flex items-center gap-4">
          <Label className="flex items-center gap-2 text-sm">
            <Switch checked={revoked} onCheckedChange={setRevoked} />
            {t("keys.show_revoked")}
          </Label>
          {scope.canWrite && (
            <Button onClick={() => setDialog({ kind: "create" })}>
              <Plus aria-hidden />
              {scope.mode === "org" ? t("keys.new_key") : t("keys.new_token")}
            </Button>
          )}
        </div>
      </div>

      {q.isPending ? (
        <Skeleton className="h-32 w-full" role="status" aria-label={t("state.loading")} />
      ) : q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : keys.length === 0 ? (
        <Empty>
          <EmptyHeader>
            <EmptyMedia variant="icon">
              <KeyRound aria-hidden />
            </EmptyMedia>
            <EmptyTitle>
              {scope.mode === "org" ? t("keys.empty") : t("keys.empty_tokens")}
            </EmptyTitle>
            <EmptyDescription>{t("keys.empty_body")}</EmptyDescription>
          </EmptyHeader>
          {scope.canWrite && (
            <EmptyContent>
              <Button onClick={() => setDialog({ kind: "create" })}>
                {scope.mode === "org" ? t("keys.new_key") : t("keys.new_token")}
              </Button>
            </EmptyContent>
          )}
        </Empty>
      ) : (
        <Table aria-label={scope.mode === "org" ? t("keys.title") : t("keys.tokens_title")}>
          <TableHeader>
            <TableRow>
              <TableHead>{t("keys.name")}</TableHead>
              <TableHead>{t("keys.kind_col")}</TableHead>
              <TableHead>{t("keys.access")}</TableHead>
              <TableHead>{t("keys.expires")}</TableHead>
              <TableHead>{t("keys.last_used")}</TableHead>
              <TableHead>
                <span className="sr-only">{t("security.actions")}</span>
              </TableHead>
            </TableRow>
          </TableHeader>
          <TableBody>
            {keys.map((k) => (
              <KeyRow
                key={k.id}
                k={k}
                scope={scope}
                rotated={rotatedFrom.has(k.id)}
                open={(d) => setDialog(d)}
              />
            ))}
          </TableBody>
        </Table>
      )}
      {q.hasNextPage && (
        <div>
          <Button
            variant="outline"
            loading={q.isFetchingNextPage}
            onClick={() => q.fetchNextPage()}
          >
            {t("keys.load_more")}
          </Button>
        </div>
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
          onClose={() => setDialog(null)}
        />
      )}
    </div>
  );
}

function KeyRow({
  k,
  scope,
  rotated,
  open,
}: {
  k: ApiKey;
  scope: KeysScope;
  rotated: boolean;
  open: (d: Dialogs) => void;
}) {
  const state = keyState(k);
  const live = state === "active";
  const env = scope.org.projects
    .flatMap((p) => p.environments.map((e) => ({ p, e })))
    .find((x) => x.e.id === k.env_id);
  return (
    <TableRow>
      <TableCell className="max-w-80">
        <button
          type="button"
          className="block max-w-full truncate text-start font-medium hover:underline focus-visible:underline"
          title={k.name}
          onClick={() => open({ kind: "detail", key: k })}
        >
          {k.name}
        </button>
        <div className="font-mono text-muted-foreground text-xs">{k.display_prefix}…</div>
        {k.description && (
          <div className="truncate text-muted-foreground text-xs" title={k.description}>
            {k.description}
          </div>
        )}
      </TableCell>
      <TableCell>
        <div className="flex flex-wrap gap-1">
          <Badge variant="outline">{kindLabel(k.kind)}</Badge>
          {state === "revoked" && <Badge variant="error">{t("keys.revoked")}</Badge>}
          {state === "expired" && <Badge variant="warning">{t("keys.expired")}</Badge>}
          {rotated && live && <Badge variant="info">{t("keys.rotating")}</Badge>}
          {k.exceeds_creator && (
            <Badge variant="warning" title={t("keys.exceeds_help")}>
              {t("keys.exceeds")}
            </Badge>
          )}
        </div>
      </TableCell>
      <TableCell className="max-w-96 text-xs">
        {env && (
          <div>
            {env.p.name} · {env.e.name}
          </div>
        )}
        {k.grants ? (
          <ul>
            {k.grants.slice(0, 3).map((g) => (
              <li key={JSON.stringify(g)} className="truncate">
                {grantLabel(g, scope.org)}
              </li>
            ))}
            {k.grants.length > 3 && (
              <li className="text-muted-foreground">
                {t("keys.more_grants", { n: k.grants.length - 3 })}
              </li>
            )}
          </ul>
        ) : (
          <span className="text-muted-foreground">
            {k.kind === "pat" ? t("keys.member_roles") : t("keys.unrestricted")}
          </span>
        )}
        <div className="text-muted-foreground">
          {k.surfaces.map(surfaceLabel).join(", ")}
          {k.ip_allow.length > 0 && ` · ${t("keys.ip_count", { n: k.ip_allow.length })}`}
        </div>
      </TableCell>
      <TableCell className="text-xs">
        {k.expires_at ? formatDateTime(k.expires_at) : t("keys.never")}
      </TableCell>
      <TableCell className="text-xs">
        {k.last_used_at ? (
          <>
            {formatDateTime(k.last_used_at)}
            {k.last_used_ip && (
              <div className="font-mono text-muted-foreground">{k.last_used_ip}</div>
            )}
          </>
        ) : (
          t("keys.never_used")
        )}
      </TableCell>
      <TableCell className="text-end">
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
            <MenuItem onClick={() => open({ kind: "detail", key: k })}>
              {t("keys.details")}
            </MenuItem>
            <MenuItem onClick={() => open({ kind: "detail", key: k, tab: "usage" })}>
              {t("keys.usage")}
            </MenuItem>
            <MenuItem onClick={() => open({ kind: "detail", key: k, tab: "audit" })}>
              {t("keys.audit")}
            </MenuItem>
            {scope.canWrite && live && ["pk", "sk", "sat", "pat"].includes(k.kind) && (
              <MenuItem onClick={() => open({ kind: "rotate", key: k })}>
                {t("keys.rotate")}
              </MenuItem>
            )}
            {scope.canWrite && !k.revoked_at && (
              <MenuItem variant="destructive" onClick={() => open({ kind: "revoke", key: k })}>
                {t("keys.revoke")}
              </MenuItem>
            )}
          </MenuPopup>
        </Menu>
      </TableCell>
    </TableRow>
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
      <Select items={items} value={value} onValueChange={(v) => onChange(String(v ?? ""))}>
        <SelectTrigger aria-label={label}>
          <SelectValue placeholder={t("keys.choose_env")} />
        </SelectTrigger>
        <SelectPopup>
          {items.map((i) => (
            <SelectItem key={i.value} value={i.value}>
              {i.label}
            </SelectItem>
          ))}
        </SelectPopup>
      </Select>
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
    <Dialog open onOpenChange={(o) => !o && onClose()} disablePointerDismissal>
      <DialogPopup className="max-w-5xl">
        <form onSubmit={submit} className="contents">
          <DialogHeader>
            <DialogTitle>{pat ? t("keys.new_token") : t("keys.new_key")}</DialogTitle>
            <DialogDescription>
              {pat ? t("keys.new_token_body") : t("keys.new_key_body")}
            </DialogDescription>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-5">
            {!pat && (
              <Choice
                label={t("keys.kind_col")}
                value={kind}
                onChange={(k) => {
                  setKind(k);
                  // a pk ships inside client apps: an expiry would break every installed copy
                  setExpiry(k === "pk" ? "never" : "90");
                }}
                options={ORG_KINDS.map((k): [KeyKind, string] => [k, kindLabel(k)])}
              />
            )}
            <p className="text-muted-foreground text-sm">
              {t(`keys.kind_help.${kind}` as MessageKey)}
            </p>
            <Field>
              <FieldLabel>{t("keys.name")}</FieldLabel>
              <Input name="name" required maxLength={200} autoFocus />
            </Field>
            {envKey && (
              <EnvPicker org={scope.org} value={envId} onChange={setEnvId} label={t("keys.env")} />
            )}
            {restricted && (
              <div className="flex flex-col gap-2">
                <h3 className="font-medium text-sm">{t("keys.grants")}</h3>
                <p className="text-muted-foreground text-xs">
                  {kind === "sat"
                    ? t("keys.grants_help_sat")
                    : kind === "pat"
                      ? t("keys.grants_help_pat")
                      : t("keys.grants_help_sk")}
                </p>
                <GrantEditor org={scope.org} rows={rows} onChange={setRows} />
              </div>
            )}
            <div className="flex flex-col gap-2">
              <Choice
                label={t("keys.expiry")}
                value={expiry}
                onChange={setExpiry}
                options={[
                  ["30", t("keys.days", { n: 30 })],
                  ["90", t("keys.days_suggested", { n: 90 })],
                  ["365", t("keys.one_year")],
                  ["custom", t("keys.custom_date")],
                  ["never", t("keys.never"), pat],
                ]}
              />
              {expiry === "custom" && (
                <Field>
                  <FieldLabel>{t("keys.expiry_date")}</FieldLabel>
                  <Input
                    type="date"
                    value={custom}
                    onChange={(e) => setCustom(e.target.value)}
                    min={new Date().toISOString().slice(0, 10)}
                  />
                </Field>
              )}
              {expiry === "never" && (
                <p className="text-muted-foreground text-xs">{t("keys.never_help")}</p>
              )}
            </div>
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
              <p role="alert" className="text-destructive-foreground text-sm">
                {localError}
              </p>
            )}
            <FormError error={create.error} />
          </DialogPanel>
          <DialogFooter>
            <Button variant="outline" onClick={onClose}>
              {t("common.cancel")}
            </Button>
            <Button type="submit" loading={create.isPending}>
              {t("keys.create")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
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
          <DialogTitle>{rotated ? t("keys.rotated_title") : t("keys.created_title")}</DialogTitle>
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
          <div className="flex flex-col gap-1 text-sm">
            <h3 className="font-medium">{t("keys.how_to_use")}</h3>
            {k.surfaces.includes("rest") && ["sat", "pat"].includes(k.kind) && (
              <code className="block break-all rounded bg-muted p-2 text-xs">
                curl -H "Authorization: Bearer {token}" {origin}/api/v1/orgs/{org.id}/keys
              </code>
            )}
            {k.surfaces.includes("git") && ["sat", "pat"].includes(k.kind) && (
              <code className="block break-all rounded bg-muted p-2 text-xs">
                git clone {origin.replace("://", `://token:${token}@`)}/{org.slug}
                /&lt;project&gt;.git
              </code>
            )}
            {k.surfaces.includes("mcp") && ["sat", "pat"].includes(k.kind) && (
              <p className="text-muted-foreground text-xs">{t("keys.mcp_help")}</p>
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
  onClose,
}: {
  k: ApiKey;
  scope: KeysScope;
  tab?: string;
  onClose: () => void;
}) {
  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup className="max-w-5xl">
        <DialogHeader>
          <DialogTitle className="break-words [overflow-wrap:anywhere]">{k.name}</DialogTitle>
          <DialogDescription>
            <span className="font-mono">{k.display_prefix}…</span> · {kindLabel(k.kind)} ·{" "}
            {t("keys.created_at", { at: formatDateTime(k.created_at) })}
            {k.expires_at
              ? ` · ${t("keys.expires_at", { at: formatDateTime(k.expires_at) })}`
              : ` · ${t("keys.never_expires")}`}
          </DialogDescription>
        </DialogHeader>
        <DialogPanel>
          {k.exceeds_creator && (
            <Alert variant="warning" className="mb-4">
              <TriangleAlert aria-hidden />
              <AlertTitle>{t("keys.exceeds")}</AlertTitle>
              <AlertDescription>{t("keys.exceeds_help")}</AlertDescription>
            </Alert>
          )}
          <Tabs defaultValue={tab ?? "settings"}>
            <TabsList>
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
        </DialogPanel>
      </DialogPopup>
    </Dialog>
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
    <form onSubmit={save} className="flex flex-col gap-5 pt-2">
      <fieldset disabled={!editable} className="contents">
        <Field>
          <FieldLabel>{t("keys.name")}</FieldLabel>
          <Input value={name} onChange={(e) => setName(e.target.value)} required maxLength={200} />
        </Field>
        {restricted && (
          <div className="flex flex-col gap-2">
            <h3 className="font-medium text-sm">{t("keys.grants")}</h3>
            <p className="text-muted-foreground text-xs">
              {grantsLock
                ? t(grantsLock)
                : k.grants
                  ? t("keys.grants_shrink")
                  : t("keys.grants_none")}
            </p>
            <GrantEditor
              org={scope.org}
              rows={rows}
              onChange={(r) => {
                setRows(r);
                setGrantsDirty(true);
              }}
              disabled={!editable || grantsLock !== null}
            />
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
      <dl className="grid grid-cols-[max-content_1fr] gap-x-4 gap-y-1 text-sm">
        <dt className="text-muted-foreground">{t("keys.id")}</dt>
        <dd className="font-mono">{k.id}</dd>
        {k.family_id && (
          <>
            <dt className="text-muted-foreground">{t("keys.family")}</dt>
            <dd className="font-mono">{k.family_id}</dd>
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
        <p role="alert" className="text-destructive-foreground text-sm">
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

  return (
    <div className="flex flex-col gap-4 pt-2">
      <div className="flex flex-wrap items-end justify-between gap-4">
        <Choice
          label={t("keys.window")}
          value={days}
          onChange={setDays}
          options={WINDOWS.map(([v, m]): [string, string] => [v, t(m)])}
        />
        <Label className="flex items-center gap-2 text-sm">
          <Switch checked={family} onCheckedChange={setFamily} />
          {t("keys.include_family")}
        </Label>
      </div>
      {q.isPending ? (
        <Skeleton className="h-40 w-full" role="status" aria-label={t("state.loading")} />
      ) : q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : first && first.summary.total.calls === 0 ? (
        <p className="text-muted-foreground text-sm">{t("keys.no_usage")}</p>
      ) : (
        first && (
          <>
            <p className="text-sm">
              {t("keys.usage_total", {
                calls: formatNumber(first.summary.total.calls),
                errors: formatNumber(first.summary.total.errors),
              })}
            </p>
            {first.truncated && (
              <Alert variant="warning">
                <AlertDescription>{t("keys.truncated")}</AlertDescription>
              </Alert>
            )}
            <UsageChart series={first.summary.series} />
            <div className="grid grid-cols-1 gap-4 lg:grid-cols-[1fr_2fr]">
              <Table aria-label={t("keys.by_op")}>
                <TableHeader>
                  <TableRow>
                    <TableHead>{t("keys.op")}</TableHead>
                    <TableHead className="text-end">{t("keys.calls")}</TableHead>
                    <TableHead className="text-end">{t("keys.errors")}</TableHead>
                  </TableRow>
                </TableHeader>
                <TableBody>
                  {first.summary.ops.map((o) => (
                    <TableRow key={o.op}>
                      <TableCell className="font-mono text-xs">{o.op}</TableCell>
                      <TableCell className="text-end tabular-nums">
                        {formatNumber(o.calls)}
                      </TableCell>
                      <TableCell className="text-end tabular-nums">
                        {formatNumber(o.errors)}
                      </TableCell>
                    </TableRow>
                  ))}
                </TableBody>
              </Table>
              <div className="flex flex-col gap-2">
                <Table aria-label={t("keys.by_op_surface_ip")}>
                  <TableHeader>
                    <TableRow>
                      <TableHead>{t("keys.op")}</TableHead>
                      <TableHead>{t("keys.surface")}</TableHead>
                      <TableHead>{t("security.ip")}</TableHead>
                      <TableHead className="text-end">{t("keys.calls")}</TableHead>
                      <TableHead className="text-end">{t("keys.errors")}</TableHead>
                      <TableHead>{t("keys.last_call")}</TableHead>
                    </TableRow>
                  </TableHeader>
                  <TableBody>
                    {rows.map((r) => (
                      <TableRow key={`${r.op}|${r.surface}|${r.ip}`}>
                        <TableCell className="font-mono text-xs">{r.op}</TableCell>
                        <TableCell>{r.surface ? surfaceLabel(r.surface) : "—"}</TableCell>
                        <TableCell className="font-mono text-xs">{r.ip ?? "—"}</TableCell>
                        <TableCell className="text-end tabular-nums">
                          {formatNumber(r.calls)}
                        </TableCell>
                        <TableCell className="text-end tabular-nums">
                          {formatNumber(r.errors)}
                        </TableCell>
                        <TableCell className="text-xs">{formatDateTime(r.last_at)}</TableCell>
                      </TableRow>
                    ))}
                  </TableBody>
                </Table>
                {q.hasNextPage && (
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
                )}
              </div>
            </div>
            <p className="text-muted-foreground text-xs">{t("keys.usage_lag")}</p>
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
  if (q.isPending)
    return <Skeleton className="mt-2 h-32 w-full" role="status" aria-label={t("state.loading")} />;
  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} />;
  if (entries.length === 0)
    return <p className="pt-2 text-muted-foreground text-sm">{t("keys.no_audit")}</p>;
  return (
    <div className="flex flex-col gap-2 pt-2">
      <Table aria-label={t("keys.audit")}>
        <TableHeader>
          <TableRow>
            <TableHead>{t("keys.when")}</TableHead>
            <TableHead>{t("keys.op")}</TableHead>
            <TableHead>{t("keys.actor")}</TableHead>
            <TableHead>{t("keys.surface")}</TableHead>
            <TableHead>{t("security.ip")}</TableHead>
            <TableHead>{t("keys.request")}</TableHead>
          </TableRow>
        </TableHeader>
        <TableBody>
          {entries.map((e) => (
            <TableRow key={e.id}>
              <TableCell className="text-xs">{formatDateTime(e.at)}</TableCell>
              <TableCell className="font-mono text-xs">
                {e.op}
                {e.resource_id && <div className="text-muted-foreground">{e.resource_id}</div>}
              </TableCell>
              <TableCell className="text-xs">
                {e.actor_kind}
                <div className="font-mono text-muted-foreground">{e.actor_id}</div>
              </TableCell>
              <TableCell>{e.via ? surfaceLabel(e.via) : "—"}</TableCell>
              <TableCell className="font-mono text-xs">{e.ip ?? "—"}</TableCell>
              <TableCell className="font-mono text-xs">{e.request_id ?? "—"}</TableCell>
            </TableRow>
          ))}
        </TableBody>
      </Table>
      {q.hasNextPage && (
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
      )}
    </div>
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
    <form onSubmit={submit} className="flex flex-col gap-4 pt-2">
      <p className="text-muted-foreground text-sm">{t("keys.check_body")}</p>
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
