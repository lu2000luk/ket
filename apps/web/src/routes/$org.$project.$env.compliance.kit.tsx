// `/compliance/kit` (08 §2.5, 06 §5.12-§5.13): the self-hoster compliance kit: the control catalog
// (compliance.controls), the evidence pack download (compliance.evidence_export, audited), the generated subprocessor
// list (compliance.subprocessors) and privacy-notice snippet (compliance.privacy_notice), and re-applying erasures
// after a backup restore (compliance.reapply_erasures).
import type { Schemas } from "@ket/api";
import { createFileRoute } from "@tanstack/react-router";
import { Download } from "lucide-react";
import { type FormEvent, useState } from "react";
import { StateBadge } from "@/components/compliance/parts";
import {
  CodeBlock,
  ConfirmButton,
  Loaded,
  Section,
  SettingsPage,
  useSave,
} from "@/components/settings/kit";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { useApi, useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/compliance/kit")({
  head: () => ({ meta: [{ title: `${t("nav.kit")} · Ket` }] }),
  component: KitPage,
});

function KitPage() {
  const { org, project } = Route.useRouteContext();
  return (
    <SettingsPage title={t("nav.kit")} description={t("kit.body")}>
      {can(org, "compliance:admin") && <Evidence />}
      {can(org, "compliance:read") && <Controls />}
      {can(org, "compliance:read") && <Subprocessors />}
      <Notice />
      {can(project, "dsr:write") && <Reapply />}
    </SettingsPage>
  );
}

function Evidence() {
  const { org } = Route.useRouteContext();
  const api = useApi();
  const [days, setDays] = useState("90");
  const [busy, setBusy] = useState(false);
  const [files, setFiles] = useState<string[] | null>(null);

  async function submit(e: FormEvent) {
    e.preventDefault();
    const n = Number(days);
    if (!Number.isInteger(n) || n < 1 || n > 366) return;
    setBusy(true);
    try {
      const r = await api.op<Schemas["ComplianceEvidenceExportOutput"]>(
        "compliance.evidence_export",
        { org_id: org.id, days: n },
      );
      setFiles(r.files ?? []);
      if (r.url) globalThis.location.assign(r.url);
    } catch (err) {
      toast.error(err);
    } finally {
      setBusy(false);
    }
  }

  return (
    <Section title={t("kit.evidence")} description={t("kit.evidence_body")}>
      <form className="flex flex-wrap items-end gap-3" onSubmit={submit}>
        <Field className="w-40">
          <FieldLabel>{t("kit.days")}</FieldLabel>
          <Input
            type="number"
            min={1}
            max={366}
            step={1}
            value={days}
            onChange={(e) => setDays(e.target.value)}
          />
        </Field>
        <Button type="submit" loading={busy}>
          <Download aria-hidden />
          {t("kit.evidence_download")}
        </Button>
      </form>
      {files && (
        <ul className="mt-3 flex flex-wrap gap-1" aria-label={t("kit.files")}>
          {files.map((f) => (
            <li key={f}>
              <Badge variant="outline">{f}</Badge>
            </li>
          ))}
        </ul>
      )}
    </Section>
  );
}

function Controls() {
  const { org } = Route.useRouteContext();
  const q = useOpQuery<Schemas["ComplianceControlsOutput"]>("compliance.controls", {
    org_id: org.id,
  });
  return (
    <Section title={t("kit.controls")} description={t("kit.controls_body")}>
      <Loaded q={q}>
        {(d) => (
          <div className="overflow-x-auto">
            <Table aria-label={t("kit.controls")}>
              <TableHeader>
                <TableRow>
                  <TableHead>{t("kit.area")}</TableHead>
                  <TableHead>{t("kit.control")}</TableHead>
                  <TableHead>SOC 2</TableHead>
                  <TableHead>ISO 27001</TableHead>
                  <TableHead>{t("kit.status")}</TableHead>
                  <TableHead>{t("kit.evidence_files")}</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody>
                {(d.controls ?? []).map((c) => (
                  <TableRow key={c.id}>
                    <TableCell className="font-medium">{c.area}</TableCell>
                    <TableCell className="min-w-64 text-xs">{c.control}</TableCell>
                    <TableCell className="whitespace-nowrap text-xs">{c.tsc}</TableCell>
                    <TableCell className="text-xs">{(c.iso ?? []).join(", ")}</TableCell>
                    <TableCell>
                      <StateBadge state={c.status === "built" ? "done" : c.status} />
                    </TableCell>
                    <TableCell className="font-mono text-xs">
                      {(c.evidence ?? []).join(", ")}
                    </TableCell>
                  </TableRow>
                ))}
              </TableBody>
            </Table>
          </div>
        )}
      </Loaded>
    </Section>
  );
}

function Subprocessors() {
  const { org } = Route.useRouteContext();
  const q = useOpQuery<Schemas["ComplianceSubprocessorsOutput"]>("compliance.subprocessors", {
    org_id: org.id,
  });
  return (
    <Section title={t("kit.subprocessors")} description={t("kit.subprocessors_body")}>
      <Loaded q={q}>
        {(d) => (
          <div className="flex flex-col gap-4">
            <Table aria-label={t("kit.subprocessors")}>
              <TableHeader>
                <TableRow>
                  <TableHead>{t("kit.category")}</TableHead>
                  <TableHead>{t("kit.name")}</TableHead>
                  <TableHead>{t("kit.host")}</TableHead>
                  <TableHead>{t("kit.purpose")}</TableHead>
                  <TableHead>{t("kit.data")}</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody>
                {(d.items ?? []).map((s) => (
                  <TableRow key={`${s.category}:${s.name}:${s.host}`}>
                    <TableCell className="text-xs">{s.category}</TableCell>
                    <TableCell className="font-medium">{s.name}</TableCell>
                    <TableCell className="font-mono text-xs">
                      {s.host ?? t("kit.inside")}
                      {s.region && <span className="block text-muted-foreground">{s.region}</span>}
                    </TableCell>
                    <TableCell className="text-xs">{s.purpose}</TableCell>
                    <TableCell className="text-xs">{s.data}</TableCell>
                  </TableRow>
                ))}
              </TableBody>
            </Table>
            <MarkdownBlock label={t("kit.subprocessors_md")} text={d.markdown ?? ""} />
          </div>
        )}
      </Loaded>
    </Section>
  );
}

function Notice() {
  const { env } = Route.useRouteContext();
  const q = useOpQuery<Schemas["CompliancePrivacyNoticeOutput"]>("compliance.privacy_notice", {
    env_id: env.id,
  });
  return (
    <Section title={t("kit.notice")} description={t("kit.notice_body")}>
      <Loaded q={q}>
        {(d) => <MarkdownBlock label={t("kit.notice")} text={d.markdown ?? ""} />}
      </Loaded>
    </Section>
  );
}

/** Generated markdown, read-only, with a copy button. */
function MarkdownBlock({ label, text }: { label: string; text: string }) {
  return (
    <div className="flex flex-col gap-2">
      <CodeBlock label={label} text={text} />
      <div>
        <Button
          size="sm"
          variant="outline"
          aria-label={t("kit.copy", { what: label })}
          onClick={() => {
            void navigator.clipboard?.writeText(text);
            toast.success(t("settings.copied"));
          }}
        >
          {t("settings.copy")}
        </Button>
      </div>
    </div>
  );
}

function Reapply() {
  const { env } = Route.useRouteContext();
  const [since, setSince] = useState("");
  const run = useSave<Schemas["ComplianceReapplyErasuresOutput"]>(
    "compliance.reapply_erasures",
    (r) => toast.success(t("kit.reapplied", { n: r.requests ?? 0 })),
    null,
  );
  return (
    <Section title={t("kit.reapply")} description={t("kit.reapply_body")}>
      <div className="flex flex-wrap items-end gap-3">
        <Field className="w-60">
          <FieldLabel>{t("kit.since")}</FieldLabel>
          <Input type="datetime-local" value={since} onChange={(e) => setSince(e.target.value)} />
          <FieldDescription>{t("kit.since_help")}</FieldDescription>
        </Field>
        <ConfirmButton
          label={t("kit.reapply_run")}
          title={t("kit.reapply")}
          description={t("kit.reapply_confirm")}
          disabled={!since}
          pending={run.isPending}
          onConfirm={() => run.mutate({ env_id: env.id, since: new Date(since).toISOString() })}
        />
      </div>
    </Section>
  );
}
