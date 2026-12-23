// The Share dialog of a dashboard or a saved insight (08 §2.14, OD-15): create a public link or an iframe embed
// (expiry, the longest range viewers may pick, allowed origins and signed URLs for embeds), then copy the link,
// the iframe snippet and, for a signed embed, the embed key and a signing snippet: all shown once. Downloads
// (`allow_export`, 15 §6.9) let viewers export CSV/XLSX/PNG through `shares.export`. Below, the
// target's live links with their expiry and last view, each revocable.
import { Check, Code2, Copy, Link2 } from "lucide-react";
import { type FormEvent, useId, useState } from "react";
import { CodeBlock, ConfirmButton, ShownOnce } from "@/components/settings/kit";
import { Alert, AlertDescription } from "@/components/ui/alert";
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
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { SegmentedControl, SegmentedControlItem } from "@/components/ui/segmented-control";
import {
  Select,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { Switch } from "@/components/ui/switch";
import { Textarea } from "@/components/ui/textarea";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { formatAgo, formatDateTime, t } from "@/lib/i18n";
import {
  type CreatedShare,
  EXPIRIES,
  EXPORT_FORMATS,
  iframeSnippet,
  isOrigin,
  MAX_RANGES,
  parseOrigins,
  type Share,
  type ShareExportFormat,
  type ShareMode,
  signingSnippet,
} from "@/lib/shares";
import { toast } from "@/lib/toast";
import { cn, popIn } from "@/lib/utils";

export interface ShareTarget {
  type: "dashboard" | "insight";
  id: string;
  name: string;
}

export function ShareDialog({
  open,
  onClose,
  orgId,
  envId,
  envName,
  target,
}: {
  open: boolean;
  onClose: () => void;
  orgId: string;
  envId: string;
  envName: string;
  target: ShareTarget;
}) {
  const [created, setCreated] = useState<CreatedShare | null>(null);
  const close = () => {
    setCreated(null);
    onClose();
  };
  return (
    // the Created screen holds secrets shown once: only its Done button closes it (no Esc, outside press or X)
    <Dialog open={open} onOpenChange={(o) => !o && !created && close()}>
      <DialogPopup className="max-w-xl" showCloseButton={!created}>
        {created ? (
          <Created
            created={created}
            name={target.name}
            onAnother={() => setCreated(null)}
            onDone={close}
          />
        ) : (
          <NewShare
            orgId={orgId}
            envId={envId}
            envName={envName}
            target={target}
            onCreated={setCreated}
          />
        )}
      </DialogPopup>
    </Dialog>
  );
}

function NewShare({
  orgId,
  envId,
  envName,
  target,
  onCreated,
}: {
  orgId: string;
  envId: string;
  envName: string;
  target: ShareTarget;
  onCreated: (c: CreatedShare) => void;
}) {
  const id = useId();
  const [mode, setMode] = useState<ShareMode>("link");
  const [expires, setExpires] = useState("30");
  const [maxRange, setMaxRange] = useState("90");
  const [label, setLabel] = useState("");
  const [originsText, setOriginsText] = useState("");
  const [originsError, setOriginsError] = useState<string | null>(null);
  const [signed, setSigned] = useState(false);
  const [allowExport, setAllowExport] = useState(false);
  const [formats, setFormats] = useState<ShareExportFormat[]>(["csv", "png"]);
  const create = useOpMutation<CreatedShare>("shares.create", {
    onSuccess: onCreated,
    onError: (e) => toast.error(e),
  });

  const origins = parseOrigins(originsText);
  const checkOrigins = () => {
    const bad = origins.find((o) => !isOrigin(o));
    const error = bad
      ? t("share.origin_invalid", { origin: bad })
      : origins.length === 0
        ? t("share.origin_required")
        : null;
    setOriginsError(error);
    return !error;
  };

  function submit(e: FormEvent) {
    e.preventDefault();
    if (mode === "embed" && !checkOrigins()) return;
    if (allowExport && formats.length === 0) return;
    create.mutate({
      env_id: envId,
      target_type: target.type,
      target_id: target.id,
      mode,
      expires_in_days: Number(expires),
      max_range_days: Number(maxRange),
      ...(label.trim() ? { label: label.trim() } : {}),
      ...(mode === "embed" ? { allowed_origins: origins, signed } : {}),
      ...(allowExport ? { allow_export: true, export_formats: formats } : {}),
    });
  }

  const expiryItems = EXPIRIES.map((d) => ({ value: String(d), label: t("share.days", { n: d }) }));
  const rangeItems = MAX_RANGES.map((d) => ({
    value: String(d),
    label: d === 1 ? t("share.range_day") : t("share.days", { n: d }),
  }));

  return (
    <form onSubmit={submit} className="contents">
      <DialogHeader>
        <DialogTitle>{t("share.title", { name: target.name })}</DialogTitle>
        <DialogDescription>
          {t(target.type === "dashboard" ? "share.body_dashboard" : "share.body_insight", {
            env: envName,
          })}
        </DialogDescription>
      </DialogHeader>
      <DialogPanel className="flex flex-col gap-6">
        <div className="flex flex-col gap-4">
          <div className="flex flex-col gap-1.5">
            <SegmentedControl aria-label={t("share.mode")}>
              {(["link", "embed"] as const).map((m) => (
                <SegmentedControlItem
                  key={m}
                  aria-pressed={mode === m}
                  data-pressed={mode === m ? "" : undefined}
                  onClick={() => setMode(m)}
                >
                  {m === "link" ? <Link2 aria-hidden /> : <Code2 aria-hidden />}
                  {t(`share.mode_${m}`)}
                </SegmentedControlItem>
              ))}
            </SegmentedControl>
            <p className="text-meta text-muted-foreground">{t(`share.mode_${mode}_help`)}</p>
          </div>

          <div className="grid gap-4 sm:grid-cols-2">
            <Field>
              <FieldLabel>{t("share.expires")}</FieldLabel>
              <Select
                items={expiryItems}
                value={expires}
                onValueChange={(v) => setExpires(String(v))}
              >
                <SelectTrigger aria-label={t("share.expires")}>
                  <SelectValue />
                </SelectTrigger>
                <SelectPopup>
                  {expiryItems.map((o) => (
                    <SelectItem key={o.value} value={o.value}>
                      {o.label}
                    </SelectItem>
                  ))}
                </SelectPopup>
              </Select>
            </Field>
            <Field>
              <FieldLabel>{t("share.max_range")}</FieldLabel>
              <Select
                items={rangeItems}
                value={maxRange}
                onValueChange={(v) => setMaxRange(String(v))}
              >
                <SelectTrigger aria-label={t("share.max_range")}>
                  <SelectValue />
                </SelectTrigger>
                <SelectPopup>
                  {rangeItems.map((o) => (
                    <SelectItem key={o.value} value={o.value}>
                      {o.label}
                    </SelectItem>
                  ))}
                </SelectPopup>
              </Select>
            </Field>
          </div>

          <Field>
            <FieldLabel>
              {t("share.label")}{" "}
              <span className="font-normal text-muted-foreground">{t("dash.optional")}</span>
            </FieldLabel>
            <Input
              value={label}
              maxLength={200}
              placeholder={t("share.label_placeholder")}
              onChange={(e) => setLabel(e.target.value)}
            />
          </Field>

          {mode === "embed" && (
            <>
              <Field>
                <FieldLabel>{t("share.origins")}</FieldLabel>
                <Textarea
                  rows={2}
                  value={originsText}
                  placeholder="https://admin.example.com"
                  className="font-mono"
                  aria-invalid={!!originsError}
                  onChange={(e) => setOriginsText(e.target.value)}
                  onBlur={checkOrigins}
                />
                {originsError ? (
                  <p role="alert" className="text-destructive-foreground text-meta">
                    {originsError}
                  </p>
                ) : (
                  <FieldDescription>
                    {t(origins.includes("*") ? "share.origins_any" : "share.origins_help")}
                  </FieldDescription>
                )}
              </Field>
              <Field className="flex-row items-start gap-3">
                <Switch id={id} checked={signed} onCheckedChange={setSigned} />
                <div className="flex flex-col gap-1">
                  <FieldLabel htmlFor={id}>{t("share.signed")}</FieldLabel>
                  <FieldDescription>{t("share.signed_help")}</FieldDescription>
                </div>
              </Field>
            </>
          )}
          <Field className="flex-row items-start gap-3">
            <Switch id={`${id}-export`} checked={allowExport} onCheckedChange={setAllowExport} />
            <div className="flex flex-col gap-1">
              <FieldLabel htmlFor={`${id}-export`}>{t("share.allow_export")}</FieldLabel>
              <FieldDescription>{t("share.allow_export_help")}</FieldDescription>
            </div>
          </Field>
          {allowExport && (
            <fieldset className="flex flex-col gap-2 pl-12">
              <legend className="sr-only">{t("share.formats")}</legend>
              <div className="flex flex-wrap gap-x-5 gap-y-2">
                {EXPORT_FORMATS.map((f) => (
                  <Label key={f} className="inline-flex items-center gap-2 font-normal">
                    <Checkbox
                      checked={formats.includes(f)}
                      onCheckedChange={(on) =>
                        setFormats((cur) =>
                          on
                            ? EXPORT_FORMATS.filter((x) => x === f || cur.includes(x))
                            : cur.filter((x) => x !== f),
                        )
                      }
                    />
                    {t(`share.format_${f}`)}
                  </Label>
                ))}
              </div>
              {formats.length === 0 && (
                <p role="alert" className="text-destructive-foreground text-meta">
                  {t("share.formats_required")}
                </p>
              )}
            </fieldset>
          )}
        </div>

        <ActiveShares orgId={orgId} envId={envId} targetId={target.id} />
      </DialogPanel>
      <DialogFooter>
        <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
        <Button type="submit" loading={create.isPending}>
          {t(mode === "link" ? "share.create_link" : "share.create_embed")}
        </Button>
      </DialogFooter>
    </form>
  );
}

/** The target's live links: what they are, until when, last seen; each revocable. */
function ActiveShares({
  orgId,
  envId,
  targetId,
}: {
  orgId: string;
  envId: string;
  targetId: string;
}) {
  const list = useOpQuery<{ shares: Share[] }>("shares.list", {
    org_id: orgId,
    env_id: envId,
    target_id: targetId,
  });
  const revoke = useOpMutation<Share>("shares.revoke", {
    onSuccess: () => toast.success(t("share.revoked")),
    onError: (e) => toast.error(e),
  });
  const shares = list.data?.shares ?? [];
  if (list.isPending || list.isError || shares.length === 0) return null;
  return (
    <section aria-label={t("share.active")} className="flex flex-col gap-2">
      <h3 className="text-section">
        {t("share.active")}{" "}
        <span className="font-normal text-muted-foreground tabular-nums">{shares.length}</span>
      </h3>
      <ul className="flex flex-col rounded-xl border">
        {shares.map((s) => (
          <li
            key={s.id}
            className="flex min-h-12 items-center gap-3 border-b px-3 py-2 last:border-0"
          >
            {s.mode === "link" ? (
              <Link2 aria-hidden className="size-4 shrink-0 text-muted-foreground" />
            ) : (
              <Code2 aria-hidden className="size-4 shrink-0 text-muted-foreground" />
            )}
            <div className="flex min-w-0 flex-1 flex-col">
              <span className="truncate font-medium text-body" title={s.label ?? undefined}>
                {s.label || shareName(s)}
              </span>
              <span className="truncate text-meta text-muted-foreground">
                <ShareFacts share={s} />
              </span>
            </div>
            <ConfirmButton
              label={t("share.revoke")}
              ariaLabel={t("share.revoke_named", { name: s.label || shareName(s) })}
              title={t("share.revoke_title")}
              description={t("share.revoke_body")}
              confirmLabel={t("share.revoke")}
              pending={revoke.isPending && revoke.variables?.id === s.id}
              onConfirm={() => revoke.mutate({ env_id: s.env_id, id: s.id })}
            />
          </li>
        ))}
      </ul>
    </section>
  );
}

/** "Link ··x9Qa" / "Embed ··x9Qa": a share without a label, by its token's last characters. */
export const shareName = (s: Pick<Share, "mode" | "token_hint">) =>
  t(s.mode === "link" ? "share.link_named" : "share.embed_named", { hint: s.token_hint });

/** Expiry, last view and signing of a share, as one meta line. */
export function ShareFacts({ share: s }: { share: Share }) {
  return (
    <>
      <time dateTime={s.expires_at} title={formatDateTime(s.expires_at)}>
        {s.status === "expired"
          ? t("share.expired_ago", { ago: formatAgo(s.expires_at) })
          : t("share.expires_in", { ago: formatAgo(s.expires_at) })}
      </time>
      {" · "}
      {s.last_viewed_at ? (
        <time dateTime={s.last_viewed_at} title={formatDateTime(s.last_viewed_at)}>
          {t("share.viewed_ago", { ago: formatAgo(s.last_viewed_at) })}
        </time>
      ) : (
        t("share.never_viewed")
      )}
      {s.signed && ` · ${t("share.signed_short")}`}
      {s.allow_export && ` · ${t("share.downloads_short")}`}
    </>
  );
}

function Created({
  created,
  name,
  onAnother,
  onDone,
}: {
  created: CreatedShare;
  name: string;
  onAnother: () => void;
  onDone: () => void;
}) {
  const embed = created.share.mode === "embed";
  return (
    <>
      <DialogHeader>
        <DialogTitle>{t(embed ? "share.created_embed" : "share.created_link")}</DialogTitle>
        <DialogDescription>{t("share.created_body")}</DialogDescription>
      </DialogHeader>
      <DialogPanel className="flex flex-col gap-4">
        <Field>
          <FieldLabel>{t("share.url")}</FieldLabel>
          <div className="flex w-full gap-2">
            <Input readOnly value={created.url} className="font-mono" aria-label={t("share.url")} />
            <CopyButton text={created.url} label={t("share.copy_link")} />
          </div>
        </Field>
        {embed && (
          <div className="flex flex-col gap-2">
            <div className="flex items-center justify-between gap-2">
              <span className="font-medium text-sm">{t("share.iframe")}</span>
              <CopyButton text={iframeSnippet(created.url, name)} label={t("share.copy_iframe")} />
            </div>
            <CodeBlock
              label={t("share.iframe")}
              text={iframeSnippet(created.url, name)}
              copyButton={false}
            />
          </div>
        )}
        {created.embed_secret && (
          <>
            <ShownOnce label={t("share.embed_key")} secret={created.embed_secret} />
            <Alert variant="info">
              <AlertDescription>{t("share.sign_help")}</AlertDescription>
            </Alert>
            <CodeBlock label={t("share.sign_snippet")} text={signingSnippet(created.url)} />
          </>
        )}
      </DialogPanel>
      <DialogFooter>
        <Button variant="ghost" onClick={onAnother}>
          {t("share.another")}
        </Button>
        <Button onClick={onDone}>{t("common.done")}</Button>
      </DialogFooter>
    </>
  );
}

export function CopyButton({ text, label }: { text: string; label: string }) {
  const [done, setDone] = useState(false);
  return (
    <Button
      type="button"
      variant="outline"
      aria-label={label}
      tooltip={label}
      onClick={() => {
        void navigator.clipboard
          ?.writeText(text)
          .then(() => {
            setDone(true);
            setTimeout(() => setDone(false), 1500);
          })
          .catch(() => toast.error(new Error(t("keys.copy_failed"))));
      }}
    >
      {done ? <Check aria-hidden className={popIn} /> : <Copy aria-hidden />}
      {/* both labels share a cell: the button is as wide as the longer one, so it does not resize */}
      <span className="grid *:[grid-area:1/1]">
        <span className={cn(done && "invisible")}>{t("share.copy")}</span>
        <span className={cn(!done && "invisible")}>{t("share.copied")}</span>
      </span>
    </Button>
  );
}
