// The "Verification", "Look", "Protection" and "Routing" tabs of the builder (14 §15): how a requester proves who they
// are, the inputs the colors derive from, which sites may embed the form and its limits, and who hears about requests.
import { Link, useParams } from "@tanstack/react-router";
import { Plus, Trash2 } from "lucide-react";
import { type ReactNode, useRef, useState } from "react";
import { Choice } from "@/components/data/parts";
import { useMembers } from "@/components/feedback/parts";
import { readIcon } from "@/components/icons/upload-tab";
import { ContextMenu, copyAction } from "@/components/ui/action-menu";
import { Alert, AlertDescription } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Picker } from "@/components/ui/picker";
import { LookEditor, Row, Segmented } from "@/components/widgets/look-editor";
import { ApiError, useOpQuery } from "@/lib/api";
import { originOf, type PartProps } from "@/lib/dsr";
import { t } from "@/lib/i18n";
import { errorMessage, toast } from "@/lib/toast";
import type { Look } from "@/lib/widgets";
import { Block, Num, Toggle } from "./kit";

export function VerificationPanel({ form, set }: PartProps) {
  const v = form.verification;
  const change = (x: Partial<typeof v>) => set("verification", { ...v, ...x });
  return (
    <Block title={t("dsrf.tab_verification")} bare>
      <Row label={t("dsrf.confirm_by")}>
        <Segmented
          label={t("dsrf.confirm_by")}
          value={v.email}
          options={[
            ["link", t("dsrf.email_link")],
            ["code", t("dsrf.email_code")],
            ["off", t("dsrf.email_off")],
          ]}
          onChange={(email) => change({ email })}
        />
      </Row>
      <Row label={t("dsrf.user_token")}>
        <Segmented
          label={t("dsrf.user_token")}
          value={v.user_token}
          options={[
            ["off", t("dsrf.token_off")],
            ["optional", t("dsrf.token_optional")],
            ["required", t("dsrf.token_required")],
          ]}
          onChange={(user_token) => change({ user_token })}
        />
      </Row>
      {v.user_token === "required" && (
        <Alert variant="info">
          <AlertDescription>{t("dsrf.token_required_note")}</AlertDescription>
        </Alert>
      )}
      <Toggle
        label={t("dsrf.manual")}
        checked={v.manual}
        onChange={(manual) => change({ manual })}
      />
      <div className="grid items-end gap-4 sm:grid-cols-2">
        <Num
          label={t("dsrf.link_ttl")}
          unit={t("dsrf.hours")}
          scale={3600}
          min={300}
          max={604_800}
          value={v.link_ttl_s}
          onChange={(link_ttl_s) => change({ link_ttl_s })}
        />
        <Num
          label={t("dsrf.code_ttl")}
          unit={t("dsrf.minutes")}
          scale={60}
          min={60}
          max={86_400}
          value={v.code_ttl_s}
          onChange={(code_ttl_s) => change({ code_ttl_s })}
        />
        <Num
          label={t("dsrf.code_attempts")}
          min={1}
          max={20}
          value={v.code_attempts}
          onChange={(code_attempts) => change({ code_attempts })}
        />
        <Num
          label={t("dsrf.expires")}
          unit={t("dsrf.days_unit")}
          scale={86_400}
          min={3600}
          max={2_592_000}
          value={v.expires_s}
          onChange={(expires_s) => change({ expires_s })}
        />
      </div>
    </Block>
  );
}

/** The logo of a public page: chosen from a file, stored at once, shown by its address. */
export function LogoRow({
  logo,
  saving,
  onLogo,
  onRemove,
}: {
  logo: string | undefined;
  saving: boolean;
  /** base64 */
  onLogo: (data: string) => void;
  onRemove: () => void;
}) {
  const file = useRef<HTMLInputElement>(null);
  const take = async (f: File | undefined) => {
    if (!f) return;
    const r = await readIcon(f);
    if ("error" in r) toast.error(new Error(r.error));
    else onLogo(r.data);
  };
  return (
    <Row label={t("dsrf.logo")}>
      {logo && (
        <span className="flex h-9 max-w-40 items-center rounded-lg border bg-background px-2">
          <img src={logo} alt={t("dsrf.logo")} className="max-h-6 max-w-full object-contain" />
        </span>
      )}
      <input
        ref={file}
        type="file"
        accept="image/png,image/svg+xml,image/webp"
        className="sr-only"
        tabIndex={-1}
        aria-hidden
        onChange={(e) => {
          void take(e.target.files?.[0]);
          e.target.value = "";
        }}
      />
      <Button
        type="button"
        variant="outline"
        size="sm"
        loading={saving}
        onClick={() => file.current?.click()}
      >
        {logo ? t("dsrf.logo_replace") : t("dsrf.logo_choose")}
      </Button>
      {logo && (
        <Button type="button" variant="ghost" size="sm" onClick={onRemove}>
          {t("dsrf.logo_remove")}
        </Button>
      )}
    </Row>
  );
}

export function LookPanel({
  form,
  set,
  onLogo,
  savingLogo,
}: PartProps & {
  /** stores a new logo (base64) at once: the page shows it by its address */
  onLogo: (data: string) => void;
  savingLogo: boolean;
}) {
  const { logo, ...look } = form.theme;
  const change = (c: Partial<Look>) =>
    set(
      "theme",
      Object.fromEntries(
        Object.entries({ ...form.theme, ...c }).filter(([, v]) => v !== undefined && v !== ""),
      ),
    );
  return (
    <Block title={t("dsrf.tab_look")} bare>
      <LogoRow
        logo={logo}
        saving={savingLogo}
        onLogo={onLogo}
        onRemove={() => {
          const { logo: _, ...rest } = form.theme;
          set("theme", rest);
        }}
      />
      <LookEditor look={look as Look} onChange={change} defaultScheme="auto" colorsOnly />
    </Block>
  );
}

type Installs = { integrations: { id?: string; name?: string; kind?: string }[] };

export function useInstalls(orgId: string, projectId: string, filter: Record<string, string>) {
  const q = useOpQuery<Installs>(
    "integrations.list",
    { org_id: orgId, project_id: projectId, limit: 200, ...filter },
    { retry: false },
  );
  const list = q.data?.integrations ?? [];
  const names = list.map((i) => i.name ?? "").filter(Boolean);
  return { list, names, loaded: !!q.data, error: q.error, retry: () => void q.refetch() };
}

/** An installed one that is gone stays choosable, so the form shows what it says. */
export const withKept = (names: string[], kept: string | null | undefined) =>
  kept && !names.includes(kept) ? [...names, kept] : names;

/** The sites that may show the page in a frame. */
export function Origins({
  title = t("dsrf.origins"),
  origins,
  onChange,
}: {
  title?: string;
  origins: string[];
  onChange: (origins: string[]) => void;
}) {
  const [site, setSite] = useState("");
  const origin = originOf(site);
  const [bad, setBad] = useState(false);
  const add = () => {
    if (!origin) return setBad(site.trim() !== "");
    if (!origins.includes(origin)) onChange([...origins, origin]);
    setSite("");
    setBad(false);
  };
  return (
    <Block title={title}>
      {origins.length > 0 && (
        <ul className="-m-1.5 flex flex-col">
          {origins.map((o) => {
            const remove = () => onChange(origins.filter((x) => x !== o));
            return (
              <ContextMenu
                key={o}
                render={<li />}
                actions={[copyAction("copy", t("copy.copy_what", { what: o }), o)]}
                className="flex min-h-9 items-center justify-between gap-2 rounded-lg px-1.5 hover:bg-muted/60"
              >
                <span className="min-w-0 truncate font-mono text-mono">{o}</span>
                <Button
                  type="button"
                  variant="ghost"
                  size="icon-sm"
                  aria-label={t("dsrf.origin_remove", { name: o })}
                  onClick={remove}
                >
                  <Trash2 aria-hidden />
                </Button>
              </ContextMenu>
            );
          })}
        </ul>
      )}
      <Field>
        <div className="flex w-full gap-2">
          <Input
            aria-label={t("dsrf.origin_add")}
            placeholder="https://example.com"
            className="flex-1 font-mono"
            value={site}
            maxLength={300}
            aria-invalid={bad || undefined}
            onChange={(e) => {
              setSite(e.target.value);
              setBad(false);
            }}
            onKeyDown={(e) => {
              if (e.key !== "Enter") return;
              e.preventDefault();
              add();
            }}
          />
          <Button type="button" variant="outline" onClick={add} disabled={!site.trim()}>
            <Plus aria-hidden />
            {t("dsrf.origin_add")}
          </Button>
        </div>
        {bad && (
          <p role="alert" className="text-destructive-foreground text-meta">
            {t("dsrf.origin_bad")}
          </p>
        )}
      </Field>
    </Block>
  );
}

/** Which bot check the page asks for, and when. */
export function Captcha({
  captcha,
  onChange,
  orgId,
  projectId,
}: {
  captcha: { integration: string | null; mode: string };
  onChange: (captcha: { integration: string | null; mode: string }) => void;
  orgId: string;
  projectId: string;
}) {
  const installs = useInstalls(orgId, projectId, { kind: "cap" });
  const caps = withKept(installs.names, captcha.integration);
  return (
    <Block title={t("dsrf.captcha")}>
      <div className="flex flex-wrap gap-4">
        <Field className="min-w-48 flex-1">
          <FieldLabel>{t("dsrf.integration")}</FieldLabel>
          <Choice
            className="w-full"
            label={t("dsrf.captcha")}
            value={captcha.integration ?? ""}
            options={[
              { value: "", label: t("dsrf.captcha_none") },
              ...caps.map((n) => ({ value: n, label: n })),
            ]}
            onChange={(n) =>
              onChange({
                integration: n || null,
                mode: !n ? "off" : captcha.mode === "off" ? "suspicious" : captcha.mode,
              })
            }
          />
        </Field>
        {captcha.integration && (
          <Field className="min-w-48 flex-1">
            <FieldLabel>{t("dsrf.captcha_mode")}</FieldLabel>
            <Choice
              className="w-full"
              label={t("dsrf.captcha_mode")}
              value={captcha.mode}
              options={[
                { value: "suspicious", label: t("dsrf.captcha_suspicious") },
                { value: "always", label: t("dsrf.captcha_always") },
                { value: "off", label: t("dsrf.captcha_off") },
              ]}
              onChange={(mode) => onChange({ ...captcha, mode })}
            />
          </Field>
        )}
      </div>
      <Installs of={installs} />
      {captcha.mode === "always" && (
        <Alert variant="info">
          <AlertDescription>{t("dsrf.captcha_no_js")}</AlertDescription>
        </Alert>
      )}
    </Block>
  );
}

export function ProtectionPanel({
  form,
  set,
  orgId,
  projectId,
}: PartProps & { orgId: string; projectId: string }) {
  const p = form.protection;
  const change = (x: Partial<typeof p>) => set("protection", { ...p, ...x });
  const rate = (label: string, key: string, max: number) => (
    <Num
      key={key}
      label={label}
      min={1}
      max={max}
      value={p.rate[key] ?? 1}
      onChange={(n) => change({ rate: { ...p.rate, [key]: n } })}
    />
  );
  return (
    <>
      <Origins
        origins={p.allowed_origins}
        onChange={(allowed_origins) => change({ allowed_origins })}
      />
      <Captcha
        captcha={p.captcha}
        onChange={(captcha) => change({ captcha })}
        orgId={orgId}
        projectId={projectId}
      />
      <Block title={t("dsrf.limits")}>
        <div className="grid items-end gap-4 sm:grid-cols-2">
          {rate(t("dsrf.ip_per_hour"), "ip_per_hour", 10_000)}
          {rate(t("dsrf.ip_per_day"), "ip_per_day", 100_000)}
          {rate(t("dsrf.subject_open"), "subject_open", 1000)}
          {rate(t("dsrf.subject_per_30_days"), "subject_per_30_days", 10_000)}
          {rate(t("dsrf.form_per_hour"), "form_per_hour", 1_000_000)}
          {rate(t("dsrf.emails_per_submission"), "emails_per_submission", 100)}
          {rate(t("dsrf.emails_per_address_day"), "emails_per_address_day", 1000)}
          <Num
            label={t("dsrf.min_fill_s")}
            unit={t("dsrf.seconds")}
            min={0}
            max={60}
            value={p.min_fill_s}
            onChange={(min_fill_s) => change({ min_fill_s })}
          />
          <Num
            label={t("dsrf.max_files")}
            min={0}
            max={20}
            value={p.max_files}
            onChange={(max_files) => change({ max_files })}
          />
          <Num
            label={t("dsrf.max_file_mb")}
            unit={t("dsrf.mb")}
            scale={1_048_576}
            min={1024}
            max={104_857_600}
            value={p.max_file_bytes}
            onChange={(max_file_bytes) => change({ max_file_bytes })}
          />
          <Num
            label={t("dsrf.max_answer_kb")}
            unit={t("dsrf.kb")}
            scale={1024}
            min={1024}
            max={1_048_576}
            value={p.max_answer_bytes}
            onChange={(max_answer_bytes) => change({ max_answer_bytes })}
          />
          <Num
            label={t("dsrf.max_downloads")}
            min={1}
            max={100}
            value={p.max_downloads}
            onChange={(max_downloads) => change({ max_downloads })}
          />
        </div>
      </Block>
    </>
  );
}

/** The way to the integrations, there whatever is installed so nothing moves when the list arrives; why it did not. */
export function Installs({
  of,
  children,
}: {
  of: ReturnType<typeof useInstalls>;
  children?: ReactNode;
}) {
  const params = useParams({ strict: false }) as { org: string; project: string; env: string };
  const denied = of.error instanceof ApiError && of.error.status === 403;
  return (
    <div className="flex flex-wrap items-center gap-2">
      {children}
      <Button
        variant="outline"
        render={<Link to="/$org/$project/$env/settings/integrations" params={params} />}
      >
        {t("dsrf.integrations")}
      </Button>
      {of.error && !of.loaded && (
        <>
          <span role="alert" className="min-w-0 break-words text-destructive-foreground text-meta">
            {denied
              ? t("dsrf.installs_denied")
              : t("dsrf.installs_error", { why: errorMessage(of.error) })}
          </span>
          {!denied && (
            <Button type="button" variant="ghost" size="sm" onClick={of.retry}>
              {t("state.retry")}
            </Button>
          )}
        </>
      )}
    </div>
  );
}

export function RoutingPanel({
  form,
  set,
  orgId,
  projectId,
}: PartProps & { orgId: string; projectId: string }) {
  const r = form.routing;
  const change = (x: Partial<typeof r>) => set("routing", { ...r, ...x });
  const installs = useInstalls(orgId, projectId, { capability: "notification_channel" });
  const channels = installs.names;
  const members = useMembers(orgId);
  const free = channels.filter((c) => !r.notify.some((n) => n.integration === c));
  const about = (on: string[]) => (on.includes("verified") ? "all" : "review");
  const options = [
    { value: "review", label: t("dsrf.notify_review") },
    { value: "all", label: t("dsrf.notify_all") },
  ];
  return (
    <>
      <Block title={t("dsrf.tab_requests")}>
        <Toggle
          label={t("dsrf.start_auto")}
          checked={r.auto_create}
          onChange={(auto_create) => change({ auto_create })}
        />
        <Field>
          <FieldLabel>{t("dsrf.assignee")}</FieldLabel>
          <Picker
            label={t("dsrf.assignee")}
            placeholder={t("dsrf.nobody")}
            options={[
              { value: "", label: t("dsrf.nobody") },
              ...[...members.values()].map((m) => ({
                value: m.id,
                label: m.name || m.email,
                hint: m.name ? m.email : undefined,
              })),
            ]}
            value={r.assignee_member_id ?? ""}
            onChange={(id) => change({ assignee_member_id: id || null })}
          />
        </Field>
      </Block>
      <Block title={t("dsrf.notify")}>
        {r.notify.length === 0 && (
          <p className="text-body text-muted-foreground">
            {installs.loaded && channels.length === 0
              ? t("dsrf.notify_no_channel")
              : t("dsrf.notify_none")}
          </p>
        )}
        {r.notify.map((n, i) => (
          <div key={n.integration} className="flex flex-wrap items-center gap-2">
            <span className="min-w-32 flex-1 truncate font-medium text-body">{n.integration}</span>
            <Choice
              size="sm"
              label={t("dsrf.notify_on")}
              value={about(n.on)}
              options={options}
              onChange={(v) =>
                change({
                  notify: r.notify.map((x, k) =>
                    k === i
                      ? { ...x, on: v === "all" ? ["verified", "needs_review"] : ["needs_review"] }
                      : x,
                  ),
                })
              }
            />
            <Button
              type="button"
              variant="ghost"
              size="icon-sm"
              aria-label={t("dsrf.notify_remove", { name: n.integration })}
              onClick={() => change({ notify: r.notify.filter((_, k) => k !== i) })}
            >
              <Trash2 aria-hidden />
            </Button>
          </div>
        ))}
        <Installs of={installs}>
          <Picker
            className="w-56"
            label={t("dsrf.notify_add")}
            placeholder={t("dsrf.notify_add")}
            disabled={free.length === 0}
            options={free.map((c) => ({ value: c, label: c }))}
            value={null}
            onChange={(c) =>
              c && change({ notify: [...r.notify, { integration: c, on: ["needs_review"] }] })
            }
          />
        </Installs>
      </Block>
    </>
  );
}
