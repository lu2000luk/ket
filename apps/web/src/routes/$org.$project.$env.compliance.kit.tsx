// `/compliance/kit` (08 §2.5, 06 §5.12-§5.13): the self-hoster compliance kit: the control catalog
// (compliance.controls), the evidence pack download (compliance.evidence_export, audited), the generated subprocessor
// list (compliance.subprocessors) and privacy-notice snippet (compliance.privacy_notice), and re-applying erasures
// after a backup restore (compliance.reapply_erasures).
import type { Schemas } from "@ket/api";
import { createFileRoute } from "@tanstack/react-router";
import { Download } from "lucide-react";
import { type FormEvent, useState } from "react";
import { StateBadge } from "@/components/compliance/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { KpiCard, KpiStrip } from "@/components/kpi";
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
    <SettingsPage wide title={t("nav.kit")} description={t("kit.body")}>
      {can(org, "compliance:read") && <Controls />}
      {can(org, "compliance:admin") && <Evidence />}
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

type Control = NonNullable<Schemas["ComplianceControlsOutput"]["controls"]>[number];
type Sub = NonNullable<Schemas["ComplianceSubprocessorsOutput"]["items"]>[number];

function Controls() {
  const { org } = Route.useRouteContext();
  const q = useOpQuery<Schemas["ComplianceControlsOutput"]>("compliance.controls", {
    org_id: org.id,
  });
  const columns: Column<Control>[] = [
    {
      id: "control",
      header: t("kit.control"),
      title: (c) => c.control,
      className: "min-w-72",
      cell: (c) => (
        <span className="flex min-w-0 flex-col">
          <span className="truncate">{c.area}</span>
          <span className="truncate font-normal text-meta text-muted-foreground">{c.control}</span>
        </span>
      ),
    },
    {
      id: "status",
      header: t("kit.status"),
      cell: (c) => <StateBadge state={c.status === "built" ? "done" : c.status} />,
    },
    {
      id: "tsc",
      header: "SOC 2",
      cell: (c) => <span className="font-mono text-mono">{c.tsc}</span>,
    },
    {
      id: "iso",
      header: "ISO 27001",
      cell: (c) => <span className="font-mono text-mono">{(c.iso ?? []).join(", ")}</span>,
    },
    {
      id: "evidence",
      header: t("kit.evidence_files"),
      title: (c) => (c.evidence ?? []).join(", "),
      className: "max-w-64",
      cell: (c) => <span className="font-mono text-mono">{(c.evidence ?? []).join(", ")}</span>,
    },
  ];
  return (
    <Section variant="bare" title={t("kit.controls")} description={t("kit.controls_body")}>
      <Loaded q={q}>
        {(d) => {
          const all = d.controls ?? [];
          const built = all.filter((c) => c.status === "built").length;
          return (
            <div className="flex flex-col gap-3">
              <KpiStrip label={t("kit.controls")}>
                <KpiCard delta={false} label={t("kit.stat_controls")} value={all.length} />
                <KpiCard delta={false} label={t("kit.stat_built")} value={built} />
                <KpiCard delta={false} label={t("kit.stat_other")} value={all.length - built} />
              </KpiStrip>
              <DataGrid
                id="kit-controls"
                label={t("kit.controls")}
                columns={columns}
                rows={all}
                rowKey={(c) => c.id ?? ""}
                maxHeight="36rem"
              />
            </div>
          );
        }}
      </Loaded>
    </Section>
  );
}

function Subprocessors() {
  const { org } = Route.useRouteContext();
  const q = useOpQuery<Schemas["ComplianceSubprocessorsOutput"]>("compliance.subprocessors", {
    org_id: org.id,
  });
  const columns: Column<Sub>[] = [
    { id: "name", header: t("kit.name"), cell: (s) => s.name },
    { id: "category", header: t("kit.category"), cell: (s) => s.category },
    {
      id: "host",
      header: t("kit.host"),
      cell: (s) => (
        <span className="flex flex-col">
          <span className="font-mono text-mono">{s.host ?? t("kit.inside")}</span>
          {s.region && <span className="text-meta text-muted-foreground">{s.region}</span>}
        </span>
      ),
    },
    { id: "purpose", header: t("kit.purpose"), title: (s) => s.purpose, cell: (s) => s.purpose },
    { id: "data", header: t("kit.data"), title: (s) => s.data, cell: (s) => s.data },
  ];
  return (
    <Section
      variant="bare"
      title={t("kit.subprocessors")}
      description={t("kit.subprocessors_body")}
    >
      <Loaded q={q}>
        {(d) => (
          <div className="flex flex-col gap-3">
            <DataGrid
              label={t("kit.subprocessors")}
              columns={columns}
              rows={d.items ?? []}
              rowKey={(s) => `${s.category}:${s.name}:${s.host}`}
              controls={false}
            />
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
