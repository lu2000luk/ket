// Deploy dialog (08 §2.4, 03 §9.3, §9.5): env, stable or canary with rollout % and auto-rollback steps, reason,
// explicit confirmation for production. `scripts.deploy` commits onto `env/<env>`; a protected env answers a
// deploy request instead (03 §21.4), which links to its approval page.
import { useQueryClient } from "@tanstack/react-query";
import { useNavigate } from "@tanstack/react-router";
import { type FormEvent, useEffect, useState } from "react";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import {
  Dialog,
  DialogClose,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { ApiError, invalidateOp, useApi } from "@/lib/api";
import { t } from "@/lib/i18n";
import type { Out, Script, ScriptVersion } from "@/lib/scripts";
import { envSwitch } from "@/lib/session";
import { errorMessage, toast } from "@/lib/toast";
import { ChoiceField, capDiff, useScope } from "./parts";

export function DeployDialog({
  open,
  onOpenChange,
  script,
  version,
  envId,
}: {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  script: Script;
  /** the version to deploy: a ready one, or a build of the editor files */
  version: () => Promise<ScriptVersion>;
  envId?: string;
}) {
  const { org, project, env } = useScope();
  const api = useApi();
  const qc = useQueryClient();
  const navigate = useNavigate();
  const [target, setTarget] = useState(envId ?? env.id);
  const [track, setTrack] = useState<"stable" | "canary">("stable");
  const [percent, setPercent] = useState("10");
  const [steps, setSteps] = useState("25,50,100");
  const [every, setEvery] = useState("600");
  const [reason, setReason] = useState("");
  const [confirmed, setConfirmed] = useState(false);
  const [busy, setBusy] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  // the escalation a refused deploy names (confirmation_required / forbidden, details.capabilities)
  const [caps, setCaps] = useState<string[]>([]);

  // biome-ignore lint/correctness/useExhaustiveDependencies: reset only when the dialog opens
  useEffect(() => {
    if (!open) return;
    setTarget(envId ?? env.id);
    setConfirmed(false);
    setError(null);
    setCaps([]);
  }, [open]);

  const targetEnv = project.environments.find((e) => e.id === target) ?? env;
  const production = envSwitch(targetEnv, "confirm_changes");

  async function submit(e: FormEvent) {
    e.preventDefault();
    setError(null);
    setCaps([]);
    try {
      setBusy(t("deploy.building"));
      const v = await version();
      if (v.status !== "ready") {
        setError(t(v.status === "building" ? "deploy.build_slow" : "deploy.build_failed"));
        return;
      }
      setBusy(t("deploy.deploying"));
      const canary = track === "canary";
      const stepList = steps
        .split(",")
        .map((s) => Number(s.trim()))
        .filter((n) => n > 0);
      const res = await api.op<Out<"scripts.deploy">>("scripts.deploy", {
        env_id: targetEnv.id,
        script_id: script.id,
        version_id: v.id,
        track,
        ...(reason ? { reason } : {}),
        ...(canary
          ? {
              rollout_bp: Math.round(Number(percent) * 100),
              auto_rollback: { steps: stepList, step_every_s: Number(every) || 600 },
            }
          : {}),
      });
      await invalidateOp(qc, "scripts.get");
      await invalidateOp(qc, "script_deployments.list");
      await invalidateOp(qc, "script_versions.list");
      // the deploy committed onto env/<env>: the editor's branch heads move
      await invalidateOp(qc, "git_refs.list");
      onOpenChange(false);
      const dr = res.deploy_request;
      if (dr?.id) {
        toast.success(t("deploy.requested"), t("deploy.requested_body", { env: targetEnv.name }));
        void navigate({
          href: `/${org.slug}/${project.slug}/${targetEnv.slug}/deploy-requests/${dr.id}`,
        });
      } else if (!toast.pullRequest(res.forge))
        toast.success(t("deploy.done", { env: targetEnv.name }));
    } catch (err) {
      setError(errorMessage(err));
      const list = err instanceof ApiError ? err.details.capabilities : undefined;
      if (Array.isArray(list)) setCaps(list.map(String));
    } finally {
      setBusy(null);
    }
  }

  return (
    // no dismiss mid-submit: the deploy would still land and navigate away under a closed dialog
    <Dialog open={open} onOpenChange={(o) => (o || !busy) && onOpenChange(o)}>
      <DialogPopup className="max-w-lg">
        <form onSubmit={submit}>
          <DialogHeader>
            <DialogTitle className="break-words">
              {t("deploy.title", { name: script.name ?? "" })}
            </DialogTitle>
            <DialogDescription>{t("deploy.body")}</DialogDescription>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-4">
            <ChoiceField
              label={t("deploy.env")}
              value={target}
              onChange={setTarget}
              choices={project.environments.map((e) => ({
                value: e.id,
                label: `${e.name} (${e.kind})`,
              }))}
            />
            <ChoiceField
              label={t("deploy.track")}
              value={track}
              onChange={(v) => setTrack(v === "canary" ? "canary" : "stable")}
              choices={[
                { value: "stable", label: t("deploy.stable") },
                { value: "canary", label: t("deploy.canary") },
              ]}
            />
            {track === "canary" && (
              <div className="grid grid-cols-1 gap-3 sm:grid-cols-3">
                <Field>
                  <FieldLabel>{t("deploy.percent")}</FieldLabel>
                  <Input
                    type="number"
                    min={0.01}
                    max={100}
                    step={0.01}
                    value={percent}
                    onChange={(e) => setPercent(e.target.value)}
                    required
                  />
                </Field>
                <Field>
                  <FieldLabel>{t("deploy.steps")}</FieldLabel>
                  <Input value={steps} onChange={(e) => setSteps(e.target.value)} />
                </Field>
                <Field>
                  <FieldLabel>{t("deploy.step_every")}</FieldLabel>
                  <Input
                    type="number"
                    min={60}
                    value={every}
                    onChange={(e) => setEvery(e.target.value)}
                  />
                </Field>
                <p className="text-muted-foreground text-xs sm:col-span-3">
                  {t("deploy.canary_body")}
                </p>
              </div>
            )}
            <OptionalFields>
              <OptionalField label={t("deploy.reason")}>
                <Field>
                  <FieldLabel>{t("deploy.reason")}</FieldLabel>
                  <Input
                    value={reason}
                    onChange={(e) => setReason(e.target.value)}
                    maxLength={500}
                  />
                </Field>
              </OptionalField>
            </OptionalFields>
            {production && (
              // biome-ignore lint/a11y/noLabelWithoutControl: the Checkbox renders the control inside the label
              <label className="flex cursor-pointer items-center gap-2 text-sm">
                <Checkbox checked={confirmed} onCheckedChange={(v) => setConfirmed(v === true)} />
                {t("deploy.confirm_production")}
              </label>
            )}
            {busy && (
              <p role="status" className="text-muted-foreground text-sm">
                {busy}
              </p>
            )}
            {error && (
              <p role="alert" className="text-destructive-foreground text-sm">
                {error}
              </p>
            )}
            {caps.length > 0 && (
              <div className="text-sm">
                <p className="text-muted-foreground">{t("deploy.caps_needed")}</p>
                <ul className="font-mono text-xs">
                  {caps.map((c) => (
                    <li key={c}>{capDiff([c])}</li>
                  ))}
                </ul>
              </div>
            )}
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="outline" disabled={!!busy} />}>
              {t("common.cancel")}
            </DialogClose>
            <Button
              type="submit"
              variant={production ? "destructive" : "default"}
              disabled={production && !confirmed}
              loading={!!busy}
            >
              {t("deploy.submit", { env: targetEnv.name })}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}
