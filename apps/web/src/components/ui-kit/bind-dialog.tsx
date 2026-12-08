// Bind (19 §11.1, §11.2): which slot of this env an item serves, optionally with its variants mapped to an
// experiment's or a flag's variants; the item's current slots can be unbound here too. `ui_kit.bind` is audited and
// becomes an approval in protected envs.
import { Link2, Plus, X } from "lucide-react";
import { type FormEvent, useEffect, useId, useState } from "react";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { useScope } from "@/components/scripts/parts";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import {
  Select,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import { errorMessage, toast } from "@/lib/toast";
import { type Kind, SLOTS, type UiBinding } from "@/lib/ui-kit";
import { Segmented } from "./parts";

const BASE = "__base";

export function BindDialog({
  open,
  onOpenChange,
  item,
  variants,
  bindings,
}: {
  open: boolean;
  onOpenChange: (o: boolean) => void;
  item: { id?: string; path?: string; kind?: string; title?: string | null };
  /** the item's variant keys */
  variants: string[];
  /** this env's bindings of the item */
  bindings: UiBinding[];
}) {
  const { env } = useScope();
  const slots = SLOTS[item.kind as Kind] ?? [];
  const [slot, setSlot] = useState(slots[0] ?? "");
  const boundId = useId();
  const [target, setTarget] = useState("");
  const [source, setSource] = useState<"experiment" | "flag">("experiment");
  const [key, setKey] = useState("");
  const [rows, setRows] = useState<[string, string][]>([]);
  const [error, setError] = useState<string | null>(null);

  // biome-ignore lint/correctness/useExhaustiveDependencies: reset when the dialog opens
  useEffect(() => {
    if (!open) return;
    setSlot(slots[0] ?? "");
    setTarget("");
    setKey("");
    setError(null);
    setRows([["control", BASE], ...variants.map((v): [string, string] => [v, v])]);
  }, [open]);

  const bind = useOpMutation<UiBinding>("ui_kit.bind");
  const unbind = useOpMutation<UiBinding>("ui_kit.unbind", {
    onSuccess: (_b, i) => toast.success(t("uikit.unbound", { slot: String(i.slot) })),
    onError: (e) => toast.error(e),
  });

  const fullSlot = slot.endsWith(":") ? `${slot}${target.trim()}` : slot;
  const ready = !!slot && (!slot.endsWith(":") || !!target.trim());

  async function submit(e: FormEvent) {
    e.preventDefault();
    setError(null);
    const map = Object.fromEntries(
      rows.filter(([v]) => v.trim()).map(([v, k]) => [v.trim(), k === BASE ? null : k]),
    );
    try {
      await bind.mutateAsync({
        env_id: env.id,
        slot: fullSlot,
        item: item.id ?? item.path ?? "",
        ...(key.trim() ? { variants: { [source]: key.trim(), map } } : {}),
      });
      toast.success(t("uikit.bound", { slot: fullSlot, env: env.name }));
      onOpenChange(false);
    } catch (err) {
      setError(errorMessage(err));
    }
  }

  return (
    <Dialog open={open} onOpenChange={(o) => (o || !bind.isPending) && onOpenChange(o)}>
      <DialogPopup>
        <form onSubmit={submit}>
          <DialogHeader>
            <DialogTitle>{t("uikit.bind_title", { env: env.name })}</DialogTitle>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-4">
            {bindings.length > 0 && (
              <section className="flex flex-col gap-2" aria-labelledby={boundId}>
                <h3 id={boundId} className="font-medium text-sm">
                  {t("uikit.current_slots")}
                </h3>
                <ul className="flex flex-col gap-1">
                  {bindings.map((b) => (
                    <li
                      key={b.slot}
                      className="flex h-8 items-center justify-between gap-2 rounded-lg bg-muted px-3"
                    >
                      <span className="truncate text-sm">
                        <SlotName slot={b.slot ?? ""} />
                      </span>
                      <Button
                        type="button"
                        size="icon-xs"
                        variant="ghost"
                        aria-label={t("uikit.unbind_slot", { slot: b.slot ?? "" })}
                        loading={unbind.isPending && unbind.variables?.slot === b.slot}
                        onClick={() => unbind.mutate({ env_id: env.id, slot: b.slot ?? "" })}
                      >
                        <X aria-hidden />
                      </Button>
                    </li>
                  ))}
                </ul>
              </section>
            )}
            <div className="grid gap-3 sm:grid-cols-2">
              <Field>
                <FieldLabel>{t("uikit.slot")}</FieldLabel>
                <Select
                  items={slots.map((s) => ({ value: s, label: slotLabel(s) }))}
                  value={slot}
                  onValueChange={(v) => setSlot(String(v))}
                >
                  <SelectTrigger aria-label={t("uikit.slot")}>
                    <SelectValue />
                  </SelectTrigger>
                  <SelectPopup>
                    {slots.map((s) => (
                      <SelectItem key={s} value={s}>
                        {slotLabel(s)}
                      </SelectItem>
                    ))}
                  </SelectPopup>
                </Select>
              </Field>
              {slot.endsWith(":") && (
                <Field>
                  <FieldLabel>
                    {t(slot.startsWith("in_app") ? "uikit.message_key" : "uikit.survey_ref")}
                  </FieldLabel>
                  <Input
                    value={target}
                    required
                    className="font-mono"
                    placeholder={slot.startsWith("in_app") ? "welcome" : "srv_… / nps"}
                    onChange={(e) => setTarget(e.target.value)}
                  />
                </Field>
              )}
            </div>
            <OptionalFields>
              <OptionalField label={t("uikit.ab_test")} set={!!key}>
                <div className="flex flex-col gap-3">
                  <Segmented
                    label={t("uikit.variant_source")}
                    value={source}
                    options={[
                      ["experiment", t("uikit.experiment")],
                      ["flag", t("uikit.flag")],
                    ]}
                    onChange={setSource}
                  />
                  <Field>
                    <FieldLabel>
                      {t(source === "experiment" ? "uikit.experiment_ref" : "uikit.flag_key")}
                    </FieldLabel>
                    <Input
                      value={key}
                      className="font-mono"
                      placeholder={
                        source === "experiment" ? "exp_… / calm-banner" : "banner-variant"
                      }
                      onChange={(e) => setKey(e.target.value)}
                    />
                  </Field>
                  <div className="flex flex-col gap-1.5">
                    {rows.map(([v, k], i) => (
                      // biome-ignore lint/suspicious/noArrayIndexKey: rows are edited in place
                      <div key={i} className="grid grid-cols-[1fr_1fr_auto] items-center gap-2">
                        <Input
                          size="sm"
                          value={v}
                          className="font-mono"
                          aria-label={t("uikit.flag_variant")}
                          onChange={(e) =>
                            setRows((r) => r.map((x, j) => (j === i ? [e.target.value, x[1]] : x)))
                          }
                        />
                        <Select
                          items={[
                            { value: BASE, label: t("uikit.base_files") },
                            ...variants.map((x) => ({ value: x, label: x })),
                          ]}
                          value={k}
                          onValueChange={(nv) =>
                            setRows((r) => r.map((x, j) => (j === i ? [x[0], String(nv)] : x)))
                          }
                        >
                          <SelectTrigger size="sm" aria-label={t("uikit.item_variant")}>
                            <SelectValue />
                          </SelectTrigger>
                          <SelectPopup>
                            <SelectItem value={BASE}>{t("uikit.base_files")}</SelectItem>
                            {variants.map((x) => (
                              <SelectItem key={x} value={x}>
                                {x}
                              </SelectItem>
                            ))}
                          </SelectPopup>
                        </Select>
                        <Button
                          type="button"
                          size="icon-xs"
                          variant="ghost"
                          aria-label={t("uikit.remove_row")}
                          onClick={() => setRows((r) => r.filter((_, j) => j !== i))}
                        >
                          <X aria-hidden />
                        </Button>
                      </div>
                    ))}
                    <Button
                      type="button"
                      size="xs"
                      variant="ghost"
                      className="self-start"
                      onClick={() => setRows((r) => [...r, ["", BASE]])}
                    >
                      <Plus aria-hidden />
                      {t("uikit.add_mapping")}
                    </Button>
                  </div>
                </div>
              </OptionalField>
            </OptionalFields>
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
            <Button type="submit" disabled={!ready} loading={bind.isPending}>
              {t("uikit.bind")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}

export function slotLabel(slot: string): string {
  const [k, rest] = slot.split(":");
  const base: Record<string, string> = {
    consent_banner: t("uikit.k_consent_banner"),
    feedback_widget: t("uikit.k_feedback_widget"),
    crash_dialog: t("uikit.k_crash_dialog"),
    survey: t("uikit.slot_survey"),
    survey_kit: t("uikit.slot_survey_kit"),
    in_app: t("uikit.slot_in_app"),
  };
  if (rest === undefined) return base[k] ?? slot;
  if (rest === "") return k === "in_app" ? t("uikit.slot_one_message") : t("uikit.slot_one_survey");
  return `${base[k] ?? k}: ${rest}`;
}

/** A slot's label with a per-survey slot named by its survey instead of its id. */
export function SlotName({ slot }: { slot: string }) {
  const { project } = useScope();
  const id = slot.startsWith("survey:") ? slot.slice("survey:".length) : "";
  const q = useOpQuery<{ name?: string }>(
    "surveys.get",
    { project_id: project.id, id },
    { enabled: !!id },
  );
  return <>{q.data?.name ? `${t("uikit.slot_survey")}: ${q.data.name}` : slotLabel(slot)}</>;
}

/** The chip of a slot this item serves: a link icon so it does not read as the item's kind badge. */
export function SlotBadge({ slot }: { slot: string }) {
  return (
    <Badge variant="info" size="sm" title={t("uikit.serves_slot", { slot: slotLabel(slot) })}>
      <Link2 aria-hidden />
      <SlotName slot={slot} />
    </Badge>
  );
}
