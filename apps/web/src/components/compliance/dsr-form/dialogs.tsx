// The dialogs of a data request form: name and address (new, rename, duplicate) and "Get code" (`dsr_forms.embed_code`).
import { ExternalLink } from "lucide-react";
import { type FormEvent, useState } from "react";
import { Loaded } from "@/components/settings/kit";
import { Alert, AlertAction, AlertDescription } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { CodeBlock } from "@/components/ui/code-block";
import { CopyButton } from "@/components/ui/copy-value";
import {
  Dialog,
  DialogClose,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Tabs, TabsList, TabsPanel, TabsTab } from "@/components/ui/tabs";
import { useOpQuery } from "@/lib/api";
import type { DataRequestForm, EmbedCode } from "@/lib/dsr";
import { t } from "@/lib/i18n";

/** The last part of a form's address from its name. */
export const slugOf = (name: string) =>
  name
    .toLowerCase()
    .normalize("NFKD")
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "")
    .slice(0, 64);

export function NameDialog({
  title,
  action,
  open,
  onOpenChange,
  form,
  base,
  examples,
  pending,
  onSubmit,
}: {
  title: string;
  action: string;
  open: boolean;
  onOpenChange: (open: boolean) => void;
  /** what is renamed; a new form or a copy has none */
  form?: Pick<DataRequestForm, "name" | "slug" | "status">;
  /** the suggested name of a copy */
  base?: string;
  /** placeholders of the name and the address */
  examples?: [name: string, slug: string];
  pending: boolean;
  onSubmit: (v: { name: string; slug: string }) => void;
}) {
  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogPopup size="sm">
        <DialogHeader>
          <DialogTitle>{title}</DialogTitle>
        </DialogHeader>
        <NameForm
          key={String(open)}
          action={action}
          form={form}
          base={base}
          examples={examples}
          pending={pending}
          onSubmit={onSubmit}
        />
      </DialogPopup>
    </Dialog>
  );
}

function NameForm({
  action,
  form,
  base,
  examples = [t("dsrf.name_placeholder"), "privacy"],
  pending,
  onSubmit,
}: {
  action: string;
  form?: Pick<DataRequestForm, "name" | "slug" | "status">;
  base?: string;
  /** placeholders of the name and the address */
  examples?: [name: string, slug: string];
  pending: boolean;
  onSubmit: (v: { name: string; slug: string }) => void;
}) {
  const [name, setName] = useState(form?.name ?? base ?? "");
  // until it is typed, the address follows the name
  const [slug, setSlug] = useState<string | null>(form?.slug ?? null);
  const address = slug ?? slugOf(name);
  const ok = /^[a-z0-9]([a-z0-9-]{0,62}[a-z0-9])?$/.test(address);
  const moved = !!form && form.status !== "draft" && address !== form.slug;
  const submit = (e: FormEvent) => {
    e.preventDefault();
    if (name.trim() && ok) onSubmit({ name: name.trim(), slug: address });
  };
  return (
    <form onSubmit={submit}>
      <DialogPanel className="flex flex-col gap-4">
        <Field>
          <FieldLabel>{t("dsrf.name")}</FieldLabel>
          <Input
            autoFocus
            required
            maxLength={120}
            value={name}
            placeholder={examples[0]}
            onChange={(e) => setName(e.target.value)}
          />
        </Field>
        <Field>
          <FieldLabel>{t("dsrf.slug")}</FieldLabel>
          <Input
            className="font-mono"
            maxLength={64}
            value={address}
            placeholder={examples[1]}
            aria-invalid={(address !== "" && !ok) || undefined}
            onChange={(e) => setSlug(e.target.value.toLowerCase())}
          />
          {/* one line kept free, so the dialog does not grow while typing */}
          <FieldDescription className="min-h-4">
            {address !== "" && !ok ? t("dsrf.slug_bad") : moved ? t("dsrf.slug_live") : null}
          </FieldDescription>
        </Field>
      </DialogPanel>
      <DialogFooter>
        <DialogClose render={<Button type="button" variant="outline" />}>
          {t("common.cancel")}
        </DialogClose>
        <Button type="submit" loading={pending} disabled={!name.trim() || !ok}>
          {action}
        </Button>
      </DialogFooter>
    </form>
  );
}

export function GetCodeDialog({
  envId,
  formId,
  open,
  onOpenChange,
  onOrigins,
}: {
  envId: string;
  formId: string;
  open: boolean;
  onOpenChange: (open: boolean) => void;
  /** goes to the setting of the sites that may embed the form */
  onOrigins: () => void;
}) {
  const q = useOpQuery<EmbedCode>(
    "dsr_forms.embed_code",
    { env_id: envId, id: formId },
    { enabled: open },
  );
  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogPopup size="lg">
        <DialogHeader>
          <DialogTitle>{t("dsrf.get_code")}</DialogTitle>
        </DialogHeader>
        <DialogPanel>
          <Loaded q={q}>{(code) => <Snippets code={code} onOrigins={onOrigins} />}</Loaded>
        </DialogPanel>
      </DialogPopup>
    </Dialog>
  );
}

export function Snippets({ code, onOrigins }: { code: EmbedCode; onOrigins: () => void }) {
  const list = code.snippets ?? [];
  const [kind, setKind] = useState(list[0]?.kind ?? "script");
  const closedSites = !code.allowed_origins?.length;
  return (
    <div className="flex flex-col gap-4">
      <div className="flex min-w-0 items-center gap-1 rounded-lg border ps-3 pe-1">
        <span className="min-w-0 flex-1 truncate py-1.5 font-mono text-mono">{code.url}</span>
        <CopyButton text={code.url ?? ""} label={t("dsrf.copy_url")} />
        <Button
          size="icon-sm"
          variant="ghost"
          aria-label={t("dsrf.open_page")}
          render={<a href={code.url} target="_blank" rel="noreferrer" />}
        >
          <ExternalLink aria-hidden />
        </Button>
      </div>
      {code.status === "draft" ? (
        <Alert variant="warning">
          <AlertDescription>{t("dsrf.code_unpublished")}</AlertDescription>
        </Alert>
      ) : (
        closedSites && (
          <Alert variant="warning">
            <AlertDescription>{t("dsrf.code_no_origin")}</AlertDescription>
            <AlertAction>
              <Button size="xs" variant="outline" onClick={onOrigins}>
                {t("dsrf.code_origins")}
              </Button>
            </AlertAction>
          </Alert>
        )
      )}
      <Tabs value={kind} onValueChange={(v) => setKind(v as typeof kind)}>
        <TabsList>
          {list.map((s) => (
            <TabsTab key={s.kind} value={s.kind}>
              {s.title}
            </TabsTab>
          ))}
        </TabsList>
        {list.map((s) => (
          <TabsPanel key={s.kind} value={s.kind} className="flex flex-col gap-3">
            <CodeBlock label={s.title ?? ""} text={s.content ?? ""} className="min-h-32" />
            {s.kind === "pinned" && (
              <p className="text-meta text-muted-foreground">{t("dsrf.code_pinned")}</p>
            )}
          </TabsPanel>
        ))}
      </Tabs>
    </div>
  );
}
