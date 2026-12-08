// New UI (19 §13.1): kind, name, an optional starter (19 §13.2), runtime and format, committed to a branch by
// `ui_kit.create`; the editor opens on the new item. "Create with agent" (19 §12) adds a prompt and an optional
// screenshot of the customer's site: the editor opens on its Agent side and sends them as the first message.
import { useNavigate } from "@tanstack/react-router";
import { ImageUp } from "lucide-react";
import { type FormEvent, useEffect, useRef, useState } from "react";
import { useRepo } from "@/components/git/shared";
import { useScope } from "@/components/scripts/parts";
import { Button } from "@/components/ui/button";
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
import {
  Select,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { Textarea } from "@/components/ui/textarea";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import { errorMessage, toast } from "@/lib/toast";
import { KIND_LABEL, KINDS, type Kind, SHOWN, type UiItem } from "@/lib/ui-kit";
import { Segmented } from "./parts";

export interface Starter {
  id: string;
  kind: string;
  design: string;
  title: string;
  files: Record<string, string>;
}

const NAME = /^[a-z0-9][a-z0-9-]{0,62}$/;
const NONE = "__none";
const SHOT_MAX = 2_000_000;
const handoffKey = (itemId: string) => `ket:uikit:agent:${itemId}`;

export interface AgentHandoff {
  prompt: string;
  image?: string | null;
}

/** The prompt and screenshot "Create with agent" left for the editor of `itemId`, read once. */
export function takeAgentHandoff(itemId: string): AgentHandoff | null {
  try {
    const raw = sessionStorage.getItem(handoffKey(itemId));
    if (!raw) return null;
    sessionStorage.removeItem(handoffKey(itemId));
    const v = JSON.parse(raw) as AgentHandoff;
    return typeof v.prompt === "string" && v.prompt ? v : null;
  } catch {
    return null;
  }
}

function putHandoff(itemId: string, h: AgentHandoff) {
  try {
    sessionStorage.setItem(handoffKey(itemId), JSON.stringify(h));
  } catch {
    // blocked or full storage: retry without the screenshot, else the editor opens without the prompt
    try {
      sessionStorage.setItem(handoffKey(itemId), JSON.stringify({ prompt: h.prompt }));
    } catch {
      // nothing left to try
    }
  }
}

export function CreateDialog({
  open,
  onOpenChange,
  kind: initialKind = "consent_banner",
  starter: initialStarter,
  agent = false,
}: {
  open: boolean;
  onOpenChange: (o: boolean) => void;
  kind?: Kind;
  starter?: string;
  /** "Create with agent": a prompt and an optional site screenshot */
  agent?: boolean;
}) {
  const { org, project, env } = useScope();
  const navigate = useNavigate();
  const { repo } = useRepo();
  const [kind, setKind] = useState<Kind>(initialKind);
  const [name, setName] = useState("");
  const [starter, setStarter] = useState(initialStarter ?? NONE);
  const [runtime, setRuntime] = useState<"preact" | "react">("preact");
  const [format, setFormat] = useState<"tsx" | "html">("tsx");
  const [branch, setBranch] = useState("");
  const [error, setError] = useState<string | null>(null);
  const [prompt, setPrompt] = useState("");
  const [shot, setShot] = useState<{ name: string; url: string } | null>(null);
  const fileInput = useRef<HTMLInputElement>(null);

  // biome-ignore lint/correctness/useExhaustiveDependencies: reset when the dialog opens
  useEffect(() => {
    if (!open) return;
    setKind(initialKind);
    setStarter(initialStarter ?? NONE);
    setName(initialStarter ? (initialStarter.split("/")[1] ?? "") : "");
    setError(null);
    setPrompt("");
    setShot(null);
  }, [open]);
  useEffect(() => {
    if (!branch && repo.data?.default_branch) setBranch(repo.data.default_branch);
  }, [branch, repo.data]);

  const starters = useOpQuery<{ starters?: Starter[] }>(
    "ui_kit.starters",
    { project_id: project.id, kind, content: false },
    { enabled: open && SHOWN.includes(kind) },
  );
  const list = SHOWN.includes(kind) ? (starters.data?.starters ?? []) : [];

  const create = useOpMutation<{ item?: UiItem | null; branch?: string }>("ui_kit.create");
  const nameOk = NAME.test(name);
  const ready = nameOk && !!branch.trim() && (!agent || !!prompt.trim());

  function pickShot(f: File | undefined) {
    if (!f) return;
    if (f.size > (SHOT_MAX * 3) / 4) {
      setError(t("uikit.site_shot_big"));
      return;
    }
    setError(null);
    const r = new FileReader();
    r.onload = () => {
      const url = String(r.result ?? "");
      if (/^data:image\/(png|jpeg|webp);base64,/.test(url) && url.length <= SHOT_MAX)
        setShot({ name: f.name, url });
      else setError(t("uikit.site_shot_big"));
    };
    r.readAsDataURL(f);
  }

  async function submit(e: FormEvent) {
    e.preventDefault();
    if (!ready) return;
    setError(null);
    try {
      const res = await create.mutateAsync({
        project_id: project.id,
        kind,
        name,
        branch: branch.trim(),
        ...(starter !== NONE ? { starter } : { runtime, format }),
      });
      onOpenChange(false);
      toast.success(t("uikit.created", { path: res.item?.path ?? name }));
      if (agent && res.item?.id)
        putHandoff(res.item.id, { prompt: prompt.trim(), image: shot?.url ?? null });
      if (res.item?.id)
        void navigate({
          to: "/$org/$project/$env/ui-kit/$itemId",
          params: { org: org.slug, project: project.slug, env: env.slug, itemId: res.item.id },
          search: { branch: res.branch ?? branch.trim() },
        });
    } catch (err) {
      setError(errorMessage(err));
    }
  }

  return (
    <Dialog open={open} onOpenChange={(o) => (o || !create.isPending) && onOpenChange(o)}>
      <DialogPopup>
        <form onSubmit={submit}>
          <DialogHeader>
            <DialogTitle>{agent ? t("uikit.create_with_agent") : t("uikit.new")}</DialogTitle>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-4">
            <div className="grid gap-3 sm:grid-cols-2">
              <Field>
                <FieldLabel>{t("uikit.kind")}</FieldLabel>
                <Select
                  items={KINDS.map((k) => ({ value: k, label: t(KIND_LABEL[k]) }))}
                  value={kind}
                  onValueChange={(v) => {
                    setKind(v as Kind);
                    setStarter(NONE);
                  }}
                >
                  <SelectTrigger aria-label={t("uikit.kind")}>
                    <SelectValue />
                  </SelectTrigger>
                  <SelectPopup>
                    {KINDS.map((k) => (
                      <SelectItem key={k} value={k}>
                        {t(KIND_LABEL[k])}
                      </SelectItem>
                    ))}
                  </SelectPopup>
                </Select>
              </Field>
              <Field>
                <FieldLabel>{t("uikit.name")}</FieldLabel>
                <Input
                  value={name}
                  onChange={(e) => setName(e.target.value.toLowerCase())}
                  placeholder="calm-nps"
                  aria-invalid={name !== "" && !nameOk}
                  autoFocus
                />
              </Field>
            </div>
            {agent && (
              <>
                <Field>
                  <FieldLabel>{t("uikit.agent_prompt")}</FieldLabel>
                  <Textarea
                    value={prompt}
                    onChange={(e) => setPrompt(e.target.value)}
                    placeholder={t("uikit.agent_prompt_placeholder")}
                    rows={3}
                    maxLength={4000}
                  />
                </Field>
                <Field>
                  <FieldLabel>{t("uikit.site_shot")}</FieldLabel>
                  {shot ? (
                    <div className="flex min-w-0 items-center gap-2">
                      <img
                        src={shot.url}
                        alt=""
                        className="h-12 w-20 shrink-0 rounded-md border object-cover object-top"
                      />
                      <span className="min-w-0 flex-1 truncate text-meta">{shot.name}</span>
                      <Button type="button" size="xs" variant="ghost" onClick={() => setShot(null)}>
                        {t("uikit.site_shot_remove")}
                      </Button>
                    </div>
                  ) : (
                    <>
                      <input
                        ref={fileInput}
                        type="file"
                        hidden
                        accept="image/png,image/jpeg,image/webp"
                        onChange={(e) => pickShot(e.target.files?.[0])}
                      />
                      <Button
                        type="button"
                        variant="outline"
                        className="self-start"
                        onClick={() => fileInput.current?.click()}
                      >
                        <ImageUp aria-hidden />
                        {t("uikit.site_shot_add")}
                      </Button>
                    </>
                  )}
                  <FieldDescription>{t("uikit.site_shot_hint")}</FieldDescription>
                </Field>
              </>
            )}
            {list.length > 0 && (
              <Field>
                <FieldLabel>{t("uikit.starter")}</FieldLabel>
                <Select
                  items={[
                    { value: NONE, label: t("uikit.starter_none") },
                    ...list.map((s) => ({ value: s.id, label: s.title })),
                  ]}
                  value={starter}
                  onValueChange={(v) => setStarter(String(v))}
                >
                  <SelectTrigger aria-label={t("uikit.starter")}>
                    <SelectValue />
                  </SelectTrigger>
                  <SelectPopup>
                    <SelectItem value={NONE}>{t("uikit.starter_none")}</SelectItem>
                    {list.map((s) => (
                      <SelectItem key={s.id} value={s.id}>
                        {s.title}
                      </SelectItem>
                    ))}
                  </SelectPopup>
                </Select>
              </Field>
            )}
            {starter === NONE && (
              <div className="flex flex-wrap gap-4">
                <Field className="w-auto">
                  <FieldLabel>{t("uikit.runtime")}</FieldLabel>
                  <Segmented
                    label={t("uikit.runtime")}
                    value={runtime}
                    options={[
                      ["preact", "Preact"],
                      ["react", "React"],
                    ]}
                    onChange={setRuntime}
                  />
                </Field>
                <Field className="w-auto">
                  <FieldLabel>{t("uikit.format")}</FieldLabel>
                  <Segmented
                    label={t("uikit.format")}
                    value={format}
                    options={[
                      ["tsx", "TSX"],
                      ["html", "HTML"],
                    ]}
                    onChange={setFormat}
                  />
                </Field>
              </div>
            )}
            <Field>
              <FieldLabel>{t("uikit.branch")}</FieldLabel>
              <Input
                value={branch}
                onChange={(e) => setBranch(e.target.value)}
                className="font-mono"
              />
              <FieldDescription>{t("uikit.branch_hint")}</FieldDescription>
            </Field>
            {error && (
              <p role="alert" className="text-destructive-foreground text-sm">
                {error}
              </p>
            )}
          </DialogPanel>
          <DialogFooter>
            <Button type="button" variant="ghost" onClick={() => onOpenChange(false)}>
              {t("common.cancel")}
            </Button>
            <Button type="submit" disabled={!ready} loading={create.isPending}>
              {agent ? t("uikit.create_with_agent") : t("uikit.create")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}
