// The sheet of a line Ket derives from the install or a member adds: a sub-processor or a processing activity. What was
// corrected shows it and goes back to the derived text with one click; only what changed is sent.
import { Undo2 } from "lucide-react";
import { type FormEvent, useState } from "react";
import { ErrorFix } from "@/components/error-fix";
import { Button } from "@/components/ui/button";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Picker } from "@/components/ui/picker";
import {
  Sheet,
  SheetBody,
  SheetFooter,
  SheetHeader,
  SheetPopup,
  SheetTitle,
} from "@/components/ui/sheet";
import { Switch } from "@/components/ui/switch";
import { Textarea } from "@/components/ui/textarea";
import { type OpName, useOpMutation } from "@/lib/api";
import { t } from "@/lib/i18n";
import { toast } from "@/lib/toast";
import { useLegal } from "./parts";

export interface EntryField {
  name: string;
  label: string;
  kind?: "text" | "long" | "date" | "select";
  max?: number;
  options?: { value: string; label: string }[];
  placeholder?: string;
  mono?: boolean;
  /** half a row on a wide sheet */
  half?: boolean;
  /** a new entry needs it */
  needed?: boolean;
  /** what a value must look like, and what to say when it does not */
  check?: [pattern: RegExp, message: string];
}
export interface Entry {
  key: string;
  name: string;
  source: "generated" | "manual";
  hidden: boolean;
  overridden: string[];
}

export function EntrySheet<E extends Entry>({
  open,
  entry,
  op,
  title,
  fields,
  hiddenLabel,
  onOpenChange,
}: {
  open: boolean;
  /** what is edited; a new one has none */
  entry?: E;
  op: OpName;
  title: string;
  fields: EntryField[];
  hiddenLabel: string;
  onOpenChange: (open: boolean) => void;
}) {
  return (
    <Sheet open={open} onOpenChange={onOpenChange}>
      <SheetPopup size="md">
        <SheetHeader>
          <SheetTitle>{entry?.name ?? title}</SheetTitle>
        </SheetHeader>
        <EntryForm
          key={`${entry?.key}-${open}`}
          entry={entry}
          op={op}
          fields={fields}
          hiddenLabel={hiddenLabel}
          onDone={() => onOpenChange(false)}
        />
      </SheetPopup>
    </Sheet>
  );
}

function EntryForm({
  entry,
  op,
  fields,
  hiddenLabel,
  onDone,
}: {
  entry?: Entry;
  op: OpName;
  fields: EntryField[];
  hiddenLabel: string;
  onDone: () => void;
}) {
  const { pid, canWrite } = useLegal();
  const old = (name: string) =>
    ((entry as Record<string, unknown> | undefined)?.[name] ?? "") as string;
  // null: back to what Ket says
  const [draft, setDraft] = useState<Record<string, string | null>>({});
  const [hidden, setHidden] = useState(entry?.hidden ?? false);
  const save = useOpMutation(op, {
    onSuccess: () => {
      toast.success(t("settings.saved"));
      onDone();
    },
  });
  const value = (name: string) => (name in draft ? (draft[name] ?? "") : old(name));
  const bad = (f: EntryField) => {
    const v = value(f.name).trim();
    if (v === "") return !entry && f.needed ? true : null;
    return f.check && !f.check[0].test(v) ? f.check[1] : null;
  };
  const changed = Object.fromEntries(
    Object.entries(draft).flatMap(([k, v]) => {
      const next = v?.trim() || null;
      return next === null && v !== null && !old(k)
        ? []
        : next === old(k)
          ? []
          : [[k, next] as const];
    }),
  );
  const dirty = Object.keys(changed).length > 0 || hidden !== (entry?.hidden ?? false);
  const submit = (e: FormEvent) => {
    e.preventDefault();
    if (!dirty || fields.some(bad)) return;
    save.mutate({ project_id: pid, key: entry?.key, ...changed, ...(entry && { hidden }) });
  };
  const set = (name: string, v: string | null) => setDraft((d) => ({ ...d, [name]: v }));
  return (
    <form onSubmit={submit} className="contents">
      <SheetBody>
        <fieldset disabled={!canWrite} className="grid min-w-0 grid-cols-2 gap-4">
          {fields.map((f) => {
            const v = value(f.name);
            const why = v !== "" && bad(f);
            const corrected =
              entry?.source === "generated" &&
              entry.overridden.includes(f.name) &&
              draft[f.name] !== null;
            const box = {
              value: v,
              maxLength: f.max ?? 300,
              placeholder: draft[f.name] === null ? t("lgx.derived") : f.placeholder,
              "aria-invalid": !!why || undefined,
              onChange: (e: { target: { value: string } }) => set(f.name, e.target.value),
            };
            return (
              <Field key={f.name} className={f.half ? "max-sm:col-span-2" : "col-span-2"}>
                <span className="flex min-h-6 w-full items-center justify-between gap-2">
                  <FieldLabel>{f.label}</FieldLabel>
                  {corrected && (
                    <Button
                      type="button"
                      size="xs"
                      variant="ghost"
                      tooltip={t("lgx.reset_hint")}
                      onClick={() => set(f.name, null)}
                    >
                      <Undo2 aria-hidden />
                      {t("lgx.corrected")}
                    </Button>
                  )}
                </span>
                {f.kind === "long" ? (
                  <Textarea rows={3} {...box} />
                ) : f.kind === "date" ? (
                  <Input type="date" {...box} />
                ) : f.kind === "select" ? (
                  <Picker
                    label={f.label}
                    placeholder="—"
                    options={[{ value: "", label: "—" }, ...(f.options ?? [])]}
                    value={v}
                    onChange={(x) => set(f.name, x || null)}
                  />
                ) : (
                  <Input className={f.mono ? "font-mono" : undefined} {...box} />
                )}
                {why && typeof why === "string" && (
                  <p role="alert" className="text-destructive-foreground text-meta">
                    {why}
                  </p>
                )}
              </Field>
            );
          })}
          {entry && (
            <Field className="col-span-2">
              <div className="flex w-full items-center justify-between gap-3">
                <FieldLabel>{hiddenLabel}</FieldLabel>
                <Switch aria-label={hiddenLabel} checked={hidden} onCheckedChange={setHidden} />
              </div>
            </Field>
          )}
        </fieldset>
        <ErrorFix error={save.error} />
      </SheetBody>
      <SheetFooter>
        <Button type="button" variant="outline" onClick={onDone}>
          {t("common.cancel")}
        </Button>
        {canWrite && (
          <Button
            type="submit"
            loading={save.isPending}
            disabled={!dirty || fields.some((f) => !!bad(f))}
          >
            {entry ? t("common.save") : t("lgx.add")}
          </Button>
        )}
      </SheetFooter>
    </form>
  );
}
