// "Add node" (26 §26, #557): name, profiles and labels create the monitor; then copyable install commands per
// platform from `krm_monitors.install_commands` (a minted token embedded once when the member may mint), and a
// waiting state that turns green on the agent's first hello. Enrollment keys are the second tab, for fleets.
import { useNavigate } from "@tanstack/react-router";
import { Ban, CircleCheck, KeyRound, Plus } from "lucide-react";
import { type FormEvent, useEffect, useRef, useState } from "react";
import { CodeBlock } from "@/components/ai-obs/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { Ago, useScope } from "@/components/scripts/parts";
import { EmptyState, QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogClose,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldDescription, FieldError, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Picker } from "@/components/ui/picker";
import { Spinner } from "@/components/ui/spinner";
import { Tabs, TabsList, TabsPanel, TabsTab } from "@/components/ui/tabs";
import { Textarea } from "@/components/ui/textarea";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import { type Monitor, NAME_RE, type Profile } from "@/lib/nodes";
import type { Out } from "@/lib/scripts";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

type Commands = Out<"krm_monitors.install_commands">;
type Command = NonNullable<Commands["commands"]>[number];
type EnrollKey = NonNullable<Out<"krm_enrollment.list">["keys"]>[number];

/** `key=value` lines (or commas) as a labels map; null when a line is not `key=value`. */
export function parseLabels(text: string): Record<string, string> | null {
  const out: Record<string, string> = {};
  for (const raw of text.split(/[\n,]/)) {
    const line = raw.trim();
    if (!line) continue;
    const i = line.indexOf("=");
    if (i <= 0) return null;
    out[line.slice(0, i).trim()] = line.slice(i + 1).trim();
  }
  return out;
}

export const PLATFORMS = ["linux", "macos", "windows", "freebsd", "docker", "kubernetes"] as const;
export type Platform = (typeof PLATFORMS)[number];
const PLATFORM_LABEL: Record<Platform, string> = {
  linux: "Linux",
  macos: "macOS",
  windows: "Windows",
  freebsd: "FreeBSD",
  docker: "Docker",
  kubernetes: "Kubernetes",
};

/** The commands of one platform tab: service installs by OS (one per arch), docker, the Helm values. */
export function platformCommands(cmds: Command[], p: Platform): Command[] {
  if (p === "docker") return cmds.filter((c) => c.method === "docker");
  if (p === "kubernetes") return cmds.filter((c) => c.method === "helm");
  return cmds.filter((c) => c.method === "service" && c.os === p);
}

export function AddNodeDialog({
  open,
  onOpenChange,
}: {
  open: boolean;
  onOpenChange: (o: boolean) => void;
}) {
  const { project } = useScope();
  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogPopup size="lg">
        {open && (
          <Tabs defaultValue="node" className="flex min-h-0 flex-1 flex-col">
            <DialogHeader className="gap-3">
              <DialogTitle>{t("nodes.add")}</DialogTitle>
              {can(project, "monitors:admin") && (
                <TabsList>
                  <TabsTab value="node">{t("nodes.wizard_node")}</TabsTab>
                  <TabsTab value="fleet">{t("nodes.enrollment_keys")}</TabsTab>
                </TabsList>
              )}
            </DialogHeader>
            <TabsPanel value="node" className="flex min-h-0 flex-1 flex-col">
              <NewNode onDone={() => onOpenChange(false)} />
            </TabsPanel>
            <TabsPanel value="fleet" className="flex min-h-0 flex-1 flex-col">
              <EnrollmentKeys />
            </TabsPanel>
          </Tabs>
        )}
      </DialogPopup>
    </Dialog>
  );
}

export function useProfileOptions(envId: string) {
  const q = useOpQuery<{ profiles: Profile[] }>("krm_profiles.list", { env_id: envId, limit: 100 });
  return (q.data?.profiles ?? []).map((p) => ({ value: p.id ?? "", label: p.name ?? "" }));
}

function NewNode({ onDone }: { onDone: () => void }) {
  const { env } = useScope();
  const [monitor, setMonitor] = useState<Monitor | null>(null);
  return monitor ? (
    <Install monitor={monitor} onDone={onDone} />
  ) : (
    <CreateForm envId={env.id} onCreated={setMonitor} onCancel={onDone} />
  );
}

function CreateForm({
  envId,
  onCreated,
  onCancel,
}: {
  envId: string;
  onCreated: (m: Monitor) => void;
  onCancel: () => void;
}) {
  const [name, setName] = useState("");
  const [profiles, setProfiles] = useState<string[]>([]);
  const [labels, setLabels] = useState("");
  const [touched, setTouched] = useState(false);
  const options = useProfileOptions(envId);
  const parsed = parseLabels(labels);
  const create = useOpMutation<Monitor>("krm_monitors.create", {
    onSuccess: (m) => onCreated(m),
    onError: (e) => toast.error(e),
  });
  const nameBad = touched && name !== "" && !NAME_RE.test(name);
  function submit(e: FormEvent) {
    e.preventDefault();
    setTouched(true);
    if (!NAME_RE.test(name) || !parsed) return;
    create.mutate({
      env_id: envId,
      name,
      ...(profiles.length ? { profile_ids: profiles } : {}),
      ...(Object.keys(parsed).length ? { labels: parsed } : {}),
    });
  }
  return (
    <form onSubmit={submit} className="flex min-h-0 flex-1 flex-col">
      <DialogPanel className="flex flex-col gap-4">
        <Field invalid={nameBad}>
          <FieldLabel>{t("nodes.name")}</FieldLabel>
          <Input
            value={name}
            onChange={(e) => setName(e.target.value.toLowerCase())}
            onBlur={() => setTouched(true)}
            placeholder="web-1"
            className="font-mono"
            required
            autoFocus
          />
          {nameBad ? (
            <FieldError match>{t("nodes.name_invalid")}</FieldError>
          ) : (
            <FieldDescription>{t("nodes.name_hint")}</FieldDescription>
          )}
        </Field>
        {options.length > 0 && (
          <Field>
            <FieldLabel>{t("nodes.profiles")}</FieldLabel>
            <Picker
              multiple
              label={t("nodes.profiles")}
              options={options}
              value={profiles}
              onChange={setProfiles}
              placeholder={t("nodes.no_profiles")}
            />
            <FieldDescription>{t("nodes.profiles_hint")}</FieldDescription>
          </Field>
        )}
        <OptionalFields>
          <OptionalField label={t("nodes.labels")} set={labels !== ""}>
            <Field invalid={!parsed}>
              <FieldLabel>{t("nodes.labels")}</FieldLabel>
              <Textarea
                rows={2}
                value={labels}
                onChange={(e) => setLabels(e.target.value)}
                placeholder={"role=web\ndc=fra1"}
                className="font-mono"
              />
              {!parsed && <FieldError match>{t("nodes.labels_invalid")}</FieldError>}
            </Field>
          </OptionalField>
        </OptionalFields>
      </DialogPanel>
      <DialogFooter>
        <Button variant="outline" onClick={onCancel}>
          {t("common.cancel")}
        </Button>
        <Button type="submit" loading={create.isPending}>
          {t("nodes.create")}
        </Button>
      </DialogFooter>
    </form>
  );
}

/** The install commands per platform tab (undefined while they load). */
export function CommandTabs({ commands }: { commands: Command[] | undefined }) {
  return (
    <Tabs defaultValue="linux">
      <TabsList aria-label={t("nodes.platform")}>
        {PLATFORMS.map((p) => (
          <TabsTab key={p} value={p}>
            {PLATFORM_LABEL[p]}
          </TabsTab>
        ))}
      </TabsList>
      {PLATFORMS.map((p) => (
        <TabsPanel key={p} value={p} className="flex flex-col gap-3 pt-4">
          {!commands ? (
            <Spinner />
          ) : (
            platformCommands(commands, p).map((c) => (
              <div key={`${c.method}-${c.os}-${c.arch}`} className="flex flex-col gap-1.5">
                {c.arch && <span className="text-meta text-muted-foreground">{c.arch}</span>}
                <CodeBlock value={c.command ?? ""} label={`${PLATFORM_LABEL[p]} ${c.arch ?? ""}`} />
                {c.note && <p className="text-meta text-muted-foreground">{c.note}</p>}
              </div>
            ))
          )}
        </TabsPanel>
      ))}
    </Tabs>
  );
}

function Install({ monitor, onDone }: { monitor: Monitor; onDone: () => void }) {
  const { org, project, env } = useScope();
  const navigate = useNavigate();
  const mint = can(project, "monitors:admin");
  // minting rotates the token, so it is a mutation run once per mount (a refetch would void the copied command);
  // without monitors:admin the query returns the <TOKEN> placeholder commands
  const minted = useOpMutation<Commands>("krm_monitors.install_commands");
  const plain = useOpQuery<Commands>(
    "krm_monitors.install_commands",
    { env_id: env.id, monitor: monitor.id },
    { enabled: !mint, staleTime: Number.POSITIVE_INFINITY, refetchOnWindowFocus: false },
  );
  const mintOnce = useRef(false);
  const runMint = () => minted.mutate({ env_id: env.id, monitor: monitor.id, mint_token: true });
  // biome-ignore lint/correctness/useExhaustiveDependencies: mints once when the step mounts
  useEffect(() => {
    if (!mint || mintOnce.current) return;
    mintOnce.current = true;
    runMint();
  }, []);
  const cmds = mint
    ? { data: minted.data, isError: minted.isError, error: minted.error, refetch: runMint }
    : plain;
  const live = useOpQuery<Monitor>(
    "krm_monitors.get",
    { env_id: env.id, monitor: monitor.id },
    {
      refetchInterval: (q) => (q.state.data && q.state.data.state !== "pending" ? false : 3000),
    },
  );
  const state = live.data?.state ?? "pending";
  const connected = state !== "pending";
  const href = `/${org.slug}/${project.slug}/${env.slug}/nodes/${monitor.id}`;
  return (
    <>
      <DialogPanel className="flex flex-col gap-4">
        {cmds.isError ? (
          <QueryError error={cmds.error} retry={() => cmds.refetch()} className="" />
        ) : (
          <CommandTabs commands={cmds.data?.commands} />
        )}
        {cmds.data?.token && (
          <p className="flex items-center gap-2 text-meta text-muted-foreground">
            <KeyRound aria-hidden className="size-3 shrink-0" />
            {t("nodes.token_once")}
          </p>
        )}
        <div
          aria-live="polite"
          className="flex min-h-10 items-center gap-2 rounded-lg border px-3 text-body"
        >
          {connected ? (
            <>
              <CircleCheck aria-hidden className="size-4 shrink-0 text-success-foreground" />
              {t("nodes.connected", { name: monitor.name ?? "" })}
            </>
          ) : (
            <>
              <Spinner className="size-4" />
              <span className="text-muted-foreground">{t("nodes.waiting")}</span>
            </>
          )}
        </div>
      </DialogPanel>
      <DialogFooter>
        <DialogClose render={<Button variant="outline" />}>{t("common.close")}</DialogClose>
        <Button
          variant={connected ? "default" : "outline"}
          onClick={() => {
            onDone();
            void navigate({ href });
          }}
        >
          {t("nodes.open_node")}
        </Button>
      </DialogFooter>
    </>
  );
}

function EnrollmentKeys() {
  const { env } = useScope();
  const keys = useOpQuery<{ keys: EnrollKey[] }>("krm_enrollment.list", {
    env_id: env.id,
    limit: 100,
  });
  const [creating, setCreating] = useState(false);
  const [minted, setMinted] = useState<string | null>(null);
  const revoke = useOpMutation("krm_enrollment.revoke", {
    onSuccess: () => toast.success(t("nodes.key_revoked")),
    onError: (e) => toast.error(e),
  });
  const columns: Column<EnrollKey>[] = [
    { id: "name", header: t("nodes.name"), cell: (k) => k.name },
    {
      id: "pattern",
      header: t("nodes.name_pattern"),
      cell: (k) => <span className="font-mono text-mono">{k.name_pattern}</span>,
    },
    {
      id: "uses",
      header: t("nodes.uses"),
      numeric: true,
      cell: (k) => (k.max_uses ? `${k.uses ?? 0} / ${k.max_uses}` : String(k.uses ?? 0)),
    },
    { id: "expires", header: t("nodes.expires"), cell: (k) => <Ago at={k.expires_at} /> },
    {
      id: "state",
      header: "",
      className: "w-0",
      hideable: false,
      cell: (k) =>
        k.revoked_at && (
          <span className="text-meta text-muted-foreground">{t("nodes.revoked")}</span>
        ),
    },
  ];
  if (creating)
    return (
      <EnrollmentForm
        onCreated={(token) => {
          setMinted(token);
          setCreating(false);
        }}
        onCancel={() => setCreating(false)}
      />
    );
  return (
    <>
      <DialogPanel className="flex flex-col gap-4">
        {minted && (
          <div className="flex flex-col gap-1.5">
            <CodeBlock value={minted} label={t("nodes.enrollment_key")} />
            <p className="text-meta text-muted-foreground">{t("nodes.key_once")}</p>
          </div>
        )}
        {keys.isError ? (
          <QueryError error={keys.error} retry={() => keys.refetch()} className="" />
        ) : (
          <DataGrid
            id="krm-enrollment"
            label={t("nodes.enrollment_keys")}
            columns={columns}
            rows={keys.data?.keys}
            loading={keys.isPending}
            rowKey={(k) => k.id ?? ""}
            rowActions={(k) => [
              !k.revoked_at && {
                id: "revoke",
                label: t("nodes.revoke"),
                icon: <Ban aria-hidden />,
                destructive: true,
                confirm: {
                  title: t("nodes.revoke_title", { name: k.name ?? "" }),
                  description: t("nodes.revoke_body"),
                },
                onSelect: () => revoke.mutateAsync({ env_id: env.id, key_id: k.id }),
              },
            ]}
            controls={false}
            empty={
              <EmptyState
                icon={<KeyRound aria-hidden />}
                title={t("nodes.no_keys")}
                action={
                  <Button onClick={() => setCreating(true)}>
                    <Plus aria-hidden />
                    {t("nodes.new_key")}
                  </Button>
                }
              />
            }
          />
        )}
      </DialogPanel>
      <DialogFooter>
        <DialogClose render={<Button variant="outline" />}>{t("common.close")}</DialogClose>
        {(keys.data?.keys.length ?? 0) > 0 && (
          <Button onClick={() => setCreating(true)}>
            <Plus aria-hidden />
            {t("nodes.new_key")}
          </Button>
        )}
      </DialogFooter>
    </>
  );
}

function EnrollmentForm({
  onCreated,
  onCancel,
}: {
  onCreated: (token: string) => void;
  onCancel: () => void;
}) {
  const { env } = useScope();
  const options = useProfileOptions(env.id);
  const [name, setName] = useState("");
  const [pattern, setPattern] = useState("");
  const [profiles, setProfiles] = useState<string[]>([]);
  const [labels, setLabels] = useState("");
  const [maxUses, setMaxUses] = useState("");
  const [expires, setExpires] = useState("");
  const parsed = parseLabels(labels);
  const create = useOpMutation<{ token?: string }>("krm_enrollment.create", {
    onSuccess: (k) => onCreated(k.token ?? ""),
    onError: (e) => toast.error(e),
  });
  function submit(e: FormEvent) {
    e.preventDefault();
    if (!parsed) return;
    create.mutate({
      env_id: env.id,
      name,
      ...(pattern ? { name_pattern: pattern } : {}),
      ...(profiles.length ? { profile_ids: profiles } : {}),
      ...(Object.keys(parsed).length ? { labels: parsed } : {}),
      ...(maxUses ? { max_uses: Number(maxUses) } : {}),
      ...(expires ? { expires_at: new Date(expires).toISOString() } : {}),
    });
  }
  return (
    <form onSubmit={submit} className="flex min-h-0 flex-1 flex-col">
      <DialogPanel className="grid gap-4 sm:grid-cols-2">
        <Field>
          <FieldLabel>{t("nodes.key_name")}</FieldLabel>
          <Input
            value={name}
            onChange={(e) => setName(e.target.value)}
            placeholder="web fleet"
            required
            autoFocus
          />
        </Field>
        <Field>
          <FieldLabel>{t("nodes.name_pattern")}</FieldLabel>
          <Input
            value={pattern}
            onChange={(e) => setPattern(e.target.value)}
            placeholder="web-*"
            className="font-mono"
          />
        </Field>
        {options.length > 0 && (
          <Field className="sm:col-span-2">
            <FieldLabel>{t("nodes.profiles")}</FieldLabel>
            <Picker
              multiple
              label={t("nodes.profiles")}
              options={options}
              value={profiles}
              onChange={setProfiles}
              placeholder={t("nodes.no_profiles")}
            />
          </Field>
        )}
        <div className="sm:col-span-2">
          <OptionalFields>
            <OptionalField label={t("nodes.labels")} set={labels !== ""}>
              <Field invalid={!parsed}>
                <FieldLabel>{t("nodes.labels")}</FieldLabel>
                <Textarea
                  rows={2}
                  value={labels}
                  onChange={(e) => setLabels(e.target.value)}
                  placeholder="role=web"
                  className="font-mono"
                />
                {!parsed && <FieldError match>{t("nodes.labels_invalid")}</FieldError>}
              </Field>
            </OptionalField>
            <OptionalField label={t("nodes.max_uses")} set={maxUses !== ""}>
              <Field>
                <FieldLabel>{t("nodes.max_uses")}</FieldLabel>
                <Input
                  type="number"
                  min={1}
                  value={maxUses}
                  onChange={(e) => setMaxUses(e.target.value)}
                  className="w-32"
                />
              </Field>
            </OptionalField>
            <OptionalField label={t("nodes.expires")} set={expires !== ""}>
              <Field>
                <FieldLabel>{t("nodes.expires")}</FieldLabel>
                <Input
                  type="date"
                  value={expires}
                  onChange={(e) => setExpires(e.target.value)}
                  className="w-44"
                />
              </Field>
            </OptionalField>
          </OptionalFields>
        </div>
      </DialogPanel>
      <DialogFooter>
        <Button variant="outline" onClick={onCancel}>
          {t("common.cancel")}
        </Button>
        <Button type="submit" loading={create.isPending}>
          {t("nodes.create_key")}
        </Button>
      </DialogFooter>
    </form>
  );
}
