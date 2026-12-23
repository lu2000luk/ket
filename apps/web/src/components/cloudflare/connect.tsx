// "Connect Cloudflare" (28 §8, #588): one dialog, two ways. Copy and paste: choose, paste each destination into
// Cloudflare's form in its own order, add the Wrangler lines, and watch the first delivery arrive; no Cloudflare token.
// With an API token: check it, then destinations, Workers (previewed, with the lines to commit), Logpush jobs and the
// Workers to read metrics of, each step optional. What exists already is found again, so a closed or half-finished run
// goes on where it was. Lazy: pages load it when it opens (`launcher.tsx`).

import { useNavigate } from "@tanstack/react-router";
import { ClipboardPaste, KeyRound } from "lucide-react";
import { type FormEvent, type ReactNode, useState } from "react";
import { Choice } from "@/components/data/parts";
import { ErrorFix } from "@/components/error-fix";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { envChoices } from "@/components/railway/connect";
import { useSave } from "@/components/settings/kit";
import { EmptyState } from "@/components/states";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import {
  Dialog,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { Radio, RadioGroup } from "@/components/ui/radio-group";
import { Skeleton } from "@/components/ui/skeleton";
import { ApiError, useOpMutation, useOpQuery } from "@/lib/api";
import { SIGNALS, type Signal, type TokenCheck } from "@/lib/cloudflare";
import { type MessageKey, t } from "@/lib/i18n";
import type { Out } from "@/lib/scripts";
import { can, type MeOrg } from "@/lib/session";
import { toast } from "@/lib/toast";
import { cn } from "@/lib/utils";
import { DestinationsStep, FinishStep, MetricsStep, WorkersStep } from "./api-steps";
import { LogpushStep } from "./logpush-step";
import { type Guide, useConnections, useDestinations } from "./parts";
import { PasteStep, WireStep } from "./paste-steps";
import { STEP_HEIGHT } from "./step";
import { CheckResult, PermissionList } from "./token";

type Mode = "api" | "paste";
const STEPS = {
  paste: ["start", "paste", "wire"],
  api: ["start", "destinations", "workers", "logpush", "metrics", "finish"],
} as const;
export type Step = (typeof STEPS)[Mode][number];

/** A connection as the steps use it: Cloudflare's names of its accounts are known right after a token check only. */
export interface Conn {
  id: string;
  name: string;
  accounts: { id: string; name?: string | null }[];
}

export interface ConnectProps {
  org: MeOrg;
  /** the environment of the page that opened it; the dialog can pick another */
  envId?: string;
  /** an existing connection and the step to start on ("Turn on export…", "New jobs…") */
  connection?: Conn;
  step?: Step;
  /** Workers to check already (`workerKey`) */
  picked?: string[];
  open: boolean;
  onOpenChange: (open: boolean) => void;
}

export default function ConnectCloudflare({ open, onOpenChange, ...props }: ConnectProps) {
  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogPopup size="lg" className={STEP_HEIGHT}>
        {/* the popup unmounts once closed, so nothing of it is kept and it stays drawn while it goes */}
        {envChoices(props.org).length > 0 ? (
          <Flow {...props} onClose={() => onOpenChange(false)} />
        ) : (
          <NoEnvironment org={props.org} />
        )}
      </DialogPopup>
    </Dialog>
  );
}

/** Data goes into an environment: without one, the way to make the first. */
function NoEnvironment({ org }: { org: MeOrg }) {
  const navigate = useNavigate();
  const project = org.projects.find((p) => can(p, "projects:admin"));
  const createEnv = useSave("environments.create", () =>
    navigate({
      href: `/${org.slug}/${project?.slug}/production/settings/integrations/cloudflare`,
    }),
  );
  return (
    <>
      <DialogHeader>
        <DialogTitle>{t("cf.connect_title")}</DialogTitle>
      </DialogHeader>
      <DialogPanel>
        <EmptyState
          level={2}
          title={t("cf.no_env")}
          description={t(project ? "cf.no_env_body" : "cf.no_env_ask")}
          action={
            project && (
              <Button
                loading={createEnv.isPending}
                onClick={() =>
                  createEnv.mutate({
                    project_id: project.id,
                    name: "Production",
                    slug: "production",
                    kind: "production",
                  })
                }
              >
                {t("cf.create_env", { project: project.name })}
              </Button>
            )
          }
        />
      </DialogPanel>
    </>
  );
}

function Flow({
  org,
  envId: from,
  connection,
  step: first,
  picked,
  onClose,
}: Omit<ConnectProps, "open" | "onOpenChange"> & { onClose: () => void }) {
  const envs = envChoices(org);
  const [envId, setEnvId] = useState(from ?? envs[0]?.value ?? "");
  const [mode, setMode] = useState<Mode>(
    connection || can(org, "integrations:admin") ? "api" : "paste",
  );
  const [step, setStep] = useState<Step>(first ?? "start");
  const [conn, setConn] = useState<Conn | null>(connection ?? null);
  const [signals, setSignals] = useState<Signal[]>([...SIGNALS]);
  // the headers of the destinations made here: Ket shows a key once
  const [headers, setHeaders] = useState<Record<string, string>>({});
  const [ids, setIds] = useState<string[]>([]);
  const [enabled, setEnabled] = useState<string[]>([]);

  const steps: readonly Step[] = STEPS[mode];
  const at = steps.indexOf(step);
  const next = () => setStep(steps[Math.min(at + 1, steps.length - 1)]);
  const back = () => setStep(steps[Math.max(at - 1, 0)]);
  const shared = { org, envId, onNext: next, onBack: back };

  return (
    <>
      <DialogHeader>
        <DialogTitle>{t("cf.connect_title")}</DialogTitle>
        <StepList steps={steps} at={at} />
      </DialogHeader>
      {step === "start" && (
        <StartStep
          org={org}
          envs={envs}
          envId={envId}
          setEnvId={setEnvId}
          mode={mode}
          setMode={setMode}
          signals={signals}
          setSignals={setSignals}
          conn={conn}
          onCancel={onClose}
          onConnected={(c) => {
            setConn(c);
            setStep("destinations");
          }}
          onPasted={(made, all) => {
            setHeaders((h) => ({ ...h, ...made }));
            setIds(all);
            setStep("paste");
          }}
        />
      )}
      {step === "paste" && (
        <PasteStep
          {...shared}
          ids={ids}
          headers={headers}
          onHeader={(id, header) => setHeaders((h) => ({ ...h, [id]: header }))}
        />
      )}
      {step === "wire" && <WireStep {...shared} ids={ids} onNext={onClose} />}
      {conn && step === "destinations" && <DestinationsStep {...shared} conn={conn} />}
      {conn && step === "workers" && (
        <WorkersStep
          {...shared}
          conn={conn}
          initial={picked}
          onEnabled={(scripts) => setEnabled((e) => [...new Set([...e, ...scripts])])}
        />
      )}
      {conn && step === "logpush" && <LogpushStep {...shared} conn={conn} />}
      {conn && step === "metrics" && <MetricsStep {...shared} conn={conn} enabled={enabled} />}
      {conn && step === "finish" && <FinishStep {...shared} conn={conn} onNext={onClose} />}
    </>
  );
}

function StepList({ steps, at }: { steps: readonly Step[]; at: number }) {
  return (
    <ol className="mt-2 flex flex-wrap gap-x-4 gap-y-1 text-meta">
      {steps.map((s, i) => (
        <li
          key={s}
          aria-current={i === at ? "step" : undefined}
          className={cn(
            "inline-flex items-center gap-1.5",
            i === at ? "font-medium text-foreground" : "text-muted-foreground",
          )}
        >
          <span
            aria-hidden
            className={cn(
              "h-1 w-4 rounded-full transition-colors duration-(--duration-fast)",
              i <= at ? "bg-foreground" : "bg-gray-400",
            )}
          />
          {t(`cf.step_${s}` as MessageKey)}
        </li>
      ))}
    </ol>
  );
}

function ModeCard({
  value,
  icon,
  title,
  body,
  disabled,
}: {
  value: Mode;
  icon: ReactNode;
  title: string;
  body: string;
  disabled?: boolean;
}) {
  return (
    <Label className="flex cursor-pointer items-start gap-3 rounded-xl border p-3 font-normal transition-colors duration-(--duration-fast) hover:bg-muted has-data-checked:border-brand has-data-disabled:cursor-not-allowed has-data-disabled:opacity-64">
      <span className="mt-0.5 text-muted-foreground [&_svg]:size-4">{icon}</span>
      <span className="flex min-w-0 flex-1 flex-col gap-0.5">
        <span className="font-medium text-body">{title}</span>
        <span className="text-meta text-muted-foreground">{body}</span>
      </span>
      <Radio value={value} disabled={disabled} className="mt-0.5" />
    </Label>
  );
}

const NEW = "new";

function StartStep({
  org,
  envs,
  envId,
  setEnvId,
  mode,
  setMode,
  signals,
  setSignals,
  conn,
  onCancel,
  onConnected,
  onPasted,
}: {
  org: MeOrg;
  envs: { value: string; label: string }[];
  envId: string;
  setEnvId: (id: string) => void;
  mode: Mode;
  setMode: (m: Mode) => void;
  signals: Signal[];
  setSignals: (s: Signal[]) => void;
  conn: Conn | null;
  onCancel: () => void;
  onConnected: (c: Conn) => void;
  onPasted: (headers: Record<string, string>, ids: string[]) => void;
}) {
  const admin = can(org, "integrations:admin");
  const project = org.projects.find((p) => p.environments.some((e) => e.id === envId));
  const installs = useConnections({ org_id: org.id, project_id: project?.id, env_id: envId });
  // setting things up through a connection takes an admin of where it lives
  const existing = (installs.data?.integrations ?? []).filter((i) =>
    can(i.scope === "org" ? org : project, "integrations:admin"),
  );
  const guide = useOpQuery<Guide>(
    "cloudflare_destinations.guide",
    { env_id: envId },
    { enabled: !!envId, staleTime: 60_000 },
  );
  const destinations = useDestinations(envId);
  const [pick, setPick] = useState<string | null>(conn?.id ?? null);
  const chosen = pick ?? existing[0]?.id ?? NEW;
  const [name, setName] = useState("");
  const [token, setToken] = useState("");
  const [account, setAccount] = useState("");
  const [checked, setChecked] = useState<{ key: string; result: TokenCheck } | null>(null);
  const [accounts, setAccounts] = useState<string[] | null>(null);
  const check = useOpMutation<TokenCheck>("cloudflare.token_check");
  const connect = useOpMutation<Out<"cloudflare.connect">>("cloudflare.connect");
  const create = useOpMutation<Out<"cloudflare_destinations.create">>(
    "cloudflare_destinations.create",
  );

  const key = `${token.trim()} ${account.trim()}`;
  const result = checked?.key === key ? checked.result : null;
  const error = check.error ?? connect.error;
  const reason = error instanceof ApiError ? error.details?.reason : undefined;
  const needsAccount = reason === "account_id_required" || reason === "account_not_visible";
  const all = result?.accounts ?? [];
  const using = accounts ?? all.map((a) => a.id ?? "");
  const useExisting = mode === "api" && chosen !== NEW;
  // a signal whose pasted destination exists goes on with it, unless a name asks for another one
  const own = (destinations.data?.destinations ?? []).filter((d) => d.mode === "paste");
  const found = (s: Signal) => (name.trim() ? undefined : own.filter((d) => d.signal === s).at(-1));

  function submit(e: FormEvent) {
    e.preventDefault();
    if (mode === "paste") {
      const missing = signals.filter((s) => !found(s));
      const kept = signals.flatMap((s) => found(s)?.id ?? []);
      if (missing.length === 0) return onPasted({}, kept);
      create.mutate(
        { env_id: envId, signals: missing, ...(name.trim() ? { name: name.trim() } : {}) },
        {
          onSuccess: (r) => {
            const made = r.destinations ?? [];
            onPasted(
              Object.fromEntries(made.flatMap((d) => (d.header ? [[d.id ?? "", d.header]] : []))),
              [...kept, ...made.map((d) => d.id ?? "")],
            );
          },
        },
      );
      return;
    }
    if (useExisting) {
      const i = existing.find((x) => x.id === chosen);
      const ids = (i?.config as { account_ids?: string[] } | undefined)?.account_ids ?? [];
      onConnected(
        conn?.id === chosen
          ? conn
          : { id: chosen, name: i?.name ?? "Cloudflare", accounts: ids.map((id) => ({ id })) },
      );
      return;
    }
    if (!result) {
      connect.reset();
      check.mutate(
        {
          org_id: org.id,
          token: token.trim(),
          ...(account.trim() ? { account_id: account.trim() } : {}),
        },
        {
          onSuccess: (r) => {
            setChecked({ key, result: r });
            setAccounts(null);
          },
        },
      );
      return;
    }
    connect.mutate(
      { org_id: org.id, token: token.trim(), account_ids: using, env_id: envId },
      {
        onSuccess: (r) => {
          toast.success(t("cf.connected_toast"));
          const c = r.connection;
          onConnected({
            id: c?.id ?? "",
            name: c?.name ?? "Cloudflare",
            accounts: all
              .filter((a) => using.includes(a.id ?? ""))
              .map((a) => ({ id: a.id ?? "", name: a.name })),
          });
        },
      },
    );
  }

  const ready =
    !!envId &&
    (mode === "paste"
      ? signals.length > 0 && !destinations.isPending
      : useExisting || (result ? using.length > 0 : token.trim().length >= 8));

  return (
    <form onSubmit={submit}>
      <DialogPanel className="flex min-h-96 flex-col gap-5">
        <RadioGroup
          aria-label={t("cf.mode")}
          className="grid gap-2 sm:grid-cols-2"
          value={mode}
          onValueChange={(v) => setMode(v as Mode)}
        >
          <ModeCard
            value="api"
            icon={<KeyRound aria-hidden />}
            title={t("cf.mode_api")}
            body={t(admin || existing.length > 0 ? "cf.mode_api_body" : "cf.mode_api_admin")}
            disabled={!admin && existing.length === 0}
          />
          <ModeCard
            value="paste"
            icon={<ClipboardPaste aria-hidden />}
            title={t("cf.mode_paste")}
            body={t("cf.mode_paste_body")}
          />
        </RadioGroup>

        <div className="grid gap-4 sm:grid-cols-2">
          <Field>
            <FieldLabel>{t("cf.env")}</FieldLabel>
            <Choice
              label={t("cf.env")}
              value={envId}
              options={envs}
              onChange={setEnvId}
              className="w-full"
            />
          </Field>
          {mode === "api" && existing.length > 0 && (
            <Field>
              <FieldLabel>{t("cf.connection")}</FieldLabel>
              <Choice
                label={t("cf.connection")}
                value={chosen}
                options={[
                  ...existing.map((i) => ({ value: i.id ?? "", label: i.name ?? "" })),
                  ...(admin ? [{ value: NEW, label: t("cf.another_token") }] : []),
                ]}
                onChange={setPick}
                className="w-full"
              />
            </Field>
          )}
          {mode === "paste" && (
            <fieldset className="flex flex-col gap-2">
              <legend className="mb-2 font-medium text-body text-muted-foreground">
                {t("cf.signals")}
              </legend>
              <div className="flex min-h-8 flex-wrap items-center gap-x-6 gap-y-2">
                {SIGNALS.map((s) => (
                  // biome-ignore lint/a11y/noLabelWithoutControl: the Checkbox renders the control
                  <label key={s} className="flex items-center gap-2 text-body">
                    <Checkbox
                      checked={signals.includes(s)}
                      onCheckedChange={(on) =>
                        setSignals(SIGNALS.filter((x) => (x === s ? on : signals.includes(x))))
                      }
                    />
                    {t(`cf.signal_${s}`)}
                  </label>
                ))}
              </div>
            </fieldset>
          )}
        </div>

        {mode === "paste" ? (
          <>
            {signals.some(found) && (
              <p className="text-meta text-muted-foreground">
                {t("cf.goes_on_with", {
                  names: signals.flatMap((s) => found(s)?.name ?? []).join(", "),
                })}
              </p>
            )}
            <OptionalFields>
              <OptionalField label={t("cf.name")} set={!!name}>
                <Field>
                  <FieldLabel>{t("cf.name")}</FieldLabel>
                  <Input
                    value={name}
                    maxLength={57}
                    onChange={(e) => setName(e.target.value)}
                    className="max-w-64 font-mono"
                    placeholder="ket-shop"
                  />
                  <FieldDescription>
                    {t("cf.name_hint", { name: name.trim() || "ket-shop" })}
                  </FieldDescription>
                </Field>
              </OptionalField>
            </OptionalFields>
            {create.error && <ErrorFix error={create.error} />}
          </>
        ) : useExisting ? null : installs.isPending ? (
          <Skeleton className="h-24 w-full" />
        ) : (
          <>
            {!result && <PermissionList tokenUrl={guide.data?.token_url} />}
            <div className="flex flex-col gap-4">
              <Field invalid={!!error}>
                <FieldLabel>{t("cf.token")}</FieldLabel>
                <Input
                  type="password"
                  autoComplete="off"
                  spellCheck={false}
                  value={token}
                  onChange={(e) => setToken(e.target.value)}
                  className="font-mono"
                />
                {error ? (
                  <ErrorFix error={error} />
                ) : (
                  <FieldDescription>{t("cf.token_hint")}</FieldDescription>
                )}
              </Field>
              {(needsAccount || account) && (
                <Field>
                  <FieldLabel>{t("cf.account_id")}</FieldLabel>
                  <Input
                    value={account}
                    onChange={(e) => setAccount(e.target.value)}
                    className="font-mono"
                    spellCheck={false}
                  />
                </Field>
              )}
            </div>
            {result && <CheckResult r={result} using={using} onUsing={setAccounts} />}
          </>
        )}
      </DialogPanel>
      <DialogFooter>
        <Button type="button" variant="outline" onClick={onCancel}>
          {t("common.cancel")}
        </Button>
        <Button
          type="submit"
          disabled={!ready}
          loading={check.isPending || connect.isPending || create.isPending}
        >
          {mode === "paste" || useExisting
            ? t("cf.next")
            : result
              ? t("cf.connect")
              : t("cf.check_token")}
        </Button>
      </DialogFooter>
    </form>
  );
}
