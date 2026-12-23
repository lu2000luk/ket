// Connecting another Ket (21 §8.2-§8.3, §16): paste a share key, or ask for access. Asking shows a code to read to the
// other admin, who types its end before approving; the integration then appears by itself. Requests still waiting are
// listed above the integrations, so closing the sheet loses nothing.
import { CircleCheck, CircleX, Send } from "lucide-react";
import { type FormEvent, type ReactNode, useEffect, useRef, useState } from "react";
import { Choice } from "@/components/data/parts";
import { ErrorFix } from "@/components/error-fix";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { Ago, Section } from "@/components/settings/kit";
import { ToggleChips } from "@/components/toggle-chips";
import { ActionMenu, ContextMenu, copyAction } from "@/components/ui/action-menu";
import { Button } from "@/components/ui/button";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { SegmentedControl, SegmentedControlItem } from "@/components/ui/segmented-control";
import { Spinner } from "@/components/ui/spinner";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import { toast } from "@/lib/toast";
import { PairingCode } from "./code";
import { durationText, Wanted } from "./requests";
import { DATA_KINDS, kindName, type Pairing, PUSH_KINDS } from "./types";

const DAY = 86_400;
const NAME = /^[a-z0-9][a-z0-9_-]{0,62}$/;

/** `https://ket.partner.example/x` → `ket-partner-example`, a name the integration can have */
export function peerName(url: string): string {
  const host =
    url
      .trim()
      .replace(/^[a-z]+:\/\//i, "")
      .split(/[/:?#]/)[0] ?? "";
  return host
    .toLowerCase()
    .replace(/[^a-z0-9_-]+/g, "-")
    .replace(/^[^a-z0-9]+|-+$/g, "")
    .slice(0, 63);
}

const words = (s: string) =>
  s
    .split(/[\s,]+/)
    .map((x) => x.trim())
    .filter(Boolean);

export interface AskDraft {
  url: string;
  /** null: follows the address */
  name: string | null;
  projects: string;
  envs: string;
  kinds: string[];
  mode: "read" | "read_write";
  ops: string;
  push: string[];
  days: string;
}

export function askInput(d: AskDraft) {
  const url = d.url.trim();
  return {
    remote_url: /^[a-z]+:\/\//i.test(url) ? url : `https://${url}`,
    name: d.name ?? peerName(d.url),
    requested: {
      projects: words(d.projects).length ? words(d.projects) : "*",
      envs: words(d.envs).length ? words(d.envs) : "*",
      data_kinds: d.kinds,
      mode: d.mode,
      ...(words(d.ops).length ? { ops: words(d.ops) } : {}),
      ...(d.push.length ? { push: d.push } : {}),
      ...(d.days ? { duration_s: Number(d.days) * DAY } : {}),
    },
  };
}

/** The two ways in: `keyForm` is the integration form for a pasted key. */
export function ConnectKet({
  envId,
  keyForm,
  onConnected,
}: {
  envId: string;
  keyForm: ReactNode;
  onConnected: (integrationId: string) => void;
}) {
  const [way, setWay] = useState<"key" | "ask">("key");
  return (
    <div className="flex flex-col gap-5">
      <SegmentedControl role="group" aria-label={t("kp.connect")}>
        {(["key", "ask"] as const).map((w) => (
          <SegmentedControlItem
            key={w}
            aria-pressed={way === w}
            data-pressed={way === w ? "" : undefined}
            onClick={() => setWay(w)}
          >
            {t(`kp.way.${w}`)}
          </SegmentedControlItem>
        ))}
      </SegmentedControl>
      {way === "key" ? keyForm : <AskForm envId={envId} onConnected={onConnected} />}
    </div>
  );
}

function AskForm({
  envId,
  onConnected,
}: {
  envId: string;
  onConnected: (integrationId: string) => void;
}) {
  const [d, setD] = useState<AskDraft>({
    url: "",
    name: null,
    projects: "",
    envs: "",
    kinds: ["events"],
    mode: "read",
    ops: "",
    push: [],
    days: "",
  });
  const set = (p: Partial<AskDraft>) => setD((x) => ({ ...x, ...p }));
  const pair = useOpMutation<Pairing>("ket_peers.pair");
  if (pair.data)
    return (
      <Waiting
        envId={envId}
        pairing={pair.data}
        onConnected={onConnected}
        onRetry={() => pair.reset()}
      />
    );
  const name = d.name ?? peerName(d.url);
  const submit = (e: FormEvent) => {
    e.preventDefault();
    pair.mutate({ env_id: envId, ...askInput(d) });
  };
  return (
    <form onSubmit={submit} className="flex flex-col gap-5">
      <Field>
        <FieldLabel>{t("kp.url")}</FieldLabel>
        <Input
          required
          inputMode="url"
          autoComplete="off"
          spellCheck={false}
          placeholder="https://ket.example.com"
          value={d.url}
          onChange={(e) => set({ url: e.target.value })}
        />
      </Field>
      <Field>
        <FieldLabel>{t("integrations.name")}</FieldLabel>
        <Input
          required
          pattern={NAME.source}
          className="font-mono"
          value={name}
          onChange={(e) => set({ name: e.target.value })}
        />
        <FieldDescription>{t("integrations.name_help")}</FieldDescription>
      </Field>
      <ToggleChips
        label={t("ks.data")}
        options={DATA_KINDS.map((k) => ({ value: k, label: kindName(k) }))}
        value={d.kinds}
        onChange={(kinds) => set({ kinds })}
      />
      <div className="grid gap-4 sm:grid-cols-2">
        <Field>
          <FieldLabel>{t("ks.projects")}</FieldLabel>
          <Input
            placeholder={t("ks.all_projects")}
            value={d.projects}
            onChange={(e) => set({ projects: e.target.value })}
          />
          <FieldDescription>{t("kp.slugs")}</FieldDescription>
        </Field>
        <Field>
          <FieldLabel>{t("ks.envs")}</FieldLabel>
          <Input
            placeholder={t("ks.all_envs")}
            value={d.envs}
            onChange={(e) => set({ envs: e.target.value })}
          />
          <FieldDescription>{t("kp.slugs")}</FieldDescription>
        </Field>
      </div>
      <OptionalFields>
        <OptionalField
          label={t("kp.writes")}
          set={d.mode === "read_write"}
          onOpen={() => set({ mode: "read_write" })}
        >
          <Choice
            label={t("ks.mode")}
            className="w-full"
            value={d.mode}
            options={(["read", "read_write"] as const).map((m) => ({
              value: m,
              label: t(`ks.mode.${m}`),
            }))}
            onChange={(m) => set({ mode: m as AskDraft["mode"] })}
          />
        </OptionalField>
        <OptionalField label={t("ks.ops")} set={d.ops !== ""}>
          <Field>
            <FieldLabel>{t("ks.ops")}</FieldLabel>
            <Input
              className="font-mono"
              placeholder="flags.*, insights.query"
              value={d.ops}
              onChange={(e) => set({ ops: e.target.value })}
            />
          </Field>
        </OptionalField>
        <OptionalField label={t("kp.push")} set={d.push.length > 0}>
          <ToggleChips
            label={t("kp.push")}
            options={PUSH_KINDS.map((k) => ({ value: k, label: kindName(k) }))}
            value={d.push}
            onChange={(push) => set({ push })}
          />
        </OptionalField>
        <OptionalField label={t("kp.lasts")} set={d.days !== ""}>
          <Choice
            label={t("kp.lasts")}
            className="w-full"
            value={d.days}
            options={["", "7", "30", "90", "365"].map((n) => ({
              value: n,
              label: durationText(n ? Number(n) * DAY : null),
            }))}
            onChange={(days) => set({ days })}
          />
        </OptionalField>
      </OptionalFields>
      {!!pair.error && <ErrorFix error={pair.error} />}
      <div>
        <Button
          type="submit"
          loading={pair.isPending}
          disabled={d.kinds.length === 0 && !d.ops.trim() && d.push.length === 0}
        >
          <Send aria-hidden />
          {t("kp.ask")}
        </Button>
      </div>
    </form>
  );
}

/** The code to read out, then what became of the request, in the same place. */
function Waiting({
  envId,
  pairing,
  onConnected,
  onRetry,
}: {
  envId: string;
  pairing: Pairing;
  onConnected: (integrationId: string) => void;
  onRetry: () => void;
}) {
  const q = useOpQuery<Pairing>(
    "ket_peers.pair_status",
    { env_id: envId, pairing_id: pairing.id },
    {
      staleTime: 0,
      refetchInterval: (r) => ((r.state.data?.status ?? "pending") === "pending" ? 2500 : false),
    },
  );
  const p = q.data ?? pairing;
  const done = useRef(onConnected);
  done.current = onConnected;
  useEffect(() => {
    if (p.status !== "connected" || !p.integration_id) return;
    toast.success(t("kp.connected", { name: p.name }));
    done.current(p.integration_id);
  }, [p.status, p.integration_id, p.name]);
  const failed = p.status !== "pending" && p.status !== "connected";
  return (
    <div className="flex flex-col gap-5">
      <div className="flex flex-col items-center gap-4 rounded-xl border bg-muted/40 px-4 py-8 text-center">
        <PairingCode code={p.code} className="justify-center" />
        <p className="max-w-sm text-balance text-body text-muted-foreground">
          {t("kp.read_out", { name: p.remote.name ?? p.remote.url })}
        </p>
        <p
          role="status"
          className="flex min-h-6 items-center gap-2 font-medium text-body [&_svg]:size-4"
        >
          {failed ? (
            <CircleX aria-hidden className="text-destructive" />
          ) : p.status === "connected" ? (
            <CircleCheck aria-hidden className="text-success" />
          ) : (
            <Spinner aria-hidden />
          )}
          {t(`kp.pairing.${p.status}`)}
        </p>
        {failed && (
          <>
            <p className="max-w-sm text-body text-muted-foreground">
              {p.error ?? t(`kp.pairing_fix.${p.status as "expired" | "rejected" | "failed"}`)}
            </p>
            <Button variant="outline" onClick={onRetry}>
              {t("kp.ask_again")}
            </Button>
          </>
        )}
      </div>
      <Wanted scope={p.requested} />
    </div>
  );
}

/**
 * The requests of an environment that still wait for the other side, and what comes below them: `children` wait until
 * the requests are known, so nothing moves down when they arrive.
 */
export function PendingPairings({
  envId,
  children,
}: {
  /** undefined: who looks cannot pair */
  envId: string | undefined;
  children: ReactNode;
}) {
  const q = useOpQuery<{ pairings: Pairing[] }>(
    "ket_peers.pairings",
    { env_id: envId, pending: true, limit: 20 },
    {
      enabled: envId !== undefined,
      refetchInterval: (r) => (r.state.data?.pairings.length ? 5000 : false),
    },
  );
  const list = q.data?.pairings ?? [];
  if (q.isLoading) return null;
  if (list.length === 0) return children;
  const waiting = (
    <Section title={t("kp.waiting")} variant="bare">
      <ul className="grid gap-3">
        {list.map((p) => {
          const actions = [
            copyAction("code", t("kp.copy_code"), p.code),
            copyAction("url", t("kp.copy_url"), p.remote.url),
          ];
          return (
            <ContextMenu
              key={p.id}
              render={<li />}
              actions={actions}
              className="flex min-w-0 flex-wrap items-center gap-x-4 gap-y-2 rounded-xl border bg-card p-4"
            >
              <div className="flex min-w-0 flex-1 flex-col gap-0.5">
                <span className="truncate font-medium font-mono text-mono">{p.name}</span>
                <span className="truncate text-meta text-muted-foreground" title={p.remote.url}>
                  {p.remote.url} · <Ago at={p.created_at} />
                </span>
              </div>
              <PairingCode code={p.code} />
              <ActionMenu label={t("ks.actions_named", { name: p.name })} actions={actions} />
            </ContextMenu>
          );
        })}
      </ul>
    </Section>
  );
  return (
    <>
      {waiting}
      {children}
    </>
  );
}
