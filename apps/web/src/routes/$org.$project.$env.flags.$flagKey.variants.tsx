// Variants and payloads (project level, every env): keys, typed values, names; enum members; for json flags (remote
// config, 05 §9) the optional JSON Schema every variant value must satisfy. Saved with `flags.update_definition`.
import { createFileRoute } from "@tanstack/react-router";
import { Plus, Trash2 } from "lucide-react";
import { useRef, useState } from "react";
import { useFlag } from "@/components/flags/use-flag";
import { JsonInput, ValueInput } from "@/components/flags/value-input";
import {
  AlertDialog,
  AlertDialogClose,
  AlertDialogDescription,
  AlertDialogFooter,
  AlertDialogHeader,
  AlertDialogPopup,
  AlertDialogTitle,
} from "@/components/ui/alert-dialog";
import { Button } from "@/components/ui/button";
import { Card, CardDescription, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { Switch } from "@/components/ui/switch";
import { Textarea } from "@/components/ui/textarea";
import { useOpMutation } from "@/lib/api";
import { type EnvFlag, NAME, parseIds, type Variant, validValue } from "@/lib/flags";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { errorMessage, toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/flags/$flagKey/variants")({
  component: Variants,
});

function Variants() {
  const { env } = Route.useRouteContext();
  const { flagKey } = Route.useParams();
  const f = useFlag(env.id, flagKey).data as EnvFlag;
  return <VariantsForm key={`${f.key}@${f.updated_at}`} flag={f} />;
}

function VariantsForm({ flag: f }: { flag: EnvFlag }) {
  const { project } = Route.useRouteContext();
  const [variants, setVariants] = useState<Variant[]>(f.variants);
  const [members, setMembers] = useState((f.enum_values ?? []).join("\n"));
  const [schemaOn, setSchemaOn] = useState(f.value_schema !== null);
  const [schema, setSchema] = useState<unknown>(f.value_schema ?? { type: "object" });
  // Stable row ids: validity and each row's local JSON text must follow the row, not its index, across removals.
  const nextId = useRef(f.variants.length);
  const [ids, setIds] = useState<number[]>(() => f.variants.map((_, i) => i));
  const [jsonOk, setJsonOk] = useState<Record<string, boolean>>({});
  const [confirm, setConfirm] = useState(false);
  const canWrite = can(project, "flags:write") && !f.archived_at;

  const enumValues = f.value_type === "enum" ? parseIds(members) : null;
  const save = useOpMutation("flags.update_definition", {
    onSuccess: () => {
      setConfirm(false);
      toast.success(t("flags.definition_saved"));
    },
    onError: (e) => toast.error(e, t("flags.save_failed")),
  });

  const keys = variants.map((v) => v.key);
  const removed = f.variants.map((v) => v.key).filter((k) => !keys.includes(k));
  const problems = [
    variants.length === 0 && t("flags.problem_no_variants"),
    variants.some((v) => !NAME.test(v.key)) && t("flags.problem_variant_key"),
    new Set(keys).size !== keys.length && t("flags.problem_variant_dup"),
    (variants.some((v) => !validValue(f.value_type, v.value, enumValues)) ||
      ids.some((id) => jsonOk[id] === false) ||
      (f.value_type === "json" && schemaOn && jsonOk.schema === false)) &&
      t("flags.problem_variant_value"),
  ].filter(Boolean) as string[];

  const setAt = (i: number, v: Variant) => setVariants((vs) => vs.map((x, j) => (j === i ? v : x)));
  const input = {
    project_id: project.id,
    key: f.key,
    variants,
    ...(enumValues ? { enum_values: enumValues } : {}),
    ...(f.value_type === "json" && schemaOn ? { value_schema: schema } : {}),
  };
  const submit = () => (removed.length ? setConfirm(true) : save.mutate(input));

  return (
    <fieldset disabled={!canWrite} className="flex min-w-0 flex-col gap-4">
      <legend className="sr-only">{t("flags.tab_variants")}</legend>
      {f.value_type === "enum" && (
        <Card>
          <CardHeader>
            <CardTitle>{t("flags.enum_members")}</CardTitle>
            <CardDescription>{t("flags.enum_members_help")}</CardDescription>
          </CardHeader>
          <CardPanel>
            <Textarea
              aria-label={t("flags.enum_members")}
              className="font-mono"
              rows={4}
              value={members}
              onChange={(e) => setMembers(e.target.value)}
            />
          </CardPanel>
        </Card>
      )}
      {f.value_type === "json" && (
        <Card>
          <CardHeader>
            <CardTitle>{t("flags.value_schema")}</CardTitle>
            <CardDescription>{t("flags.value_schema_help")}</CardDescription>
          </CardHeader>
          <CardPanel className="flex flex-col gap-3">
            <Label className="flex items-center gap-2">
              <Switch checked={schemaOn} onCheckedChange={setSchemaOn} />
              {t("flags.value_schema_on")}
            </Label>
            {schemaOn && (
              <JsonInput
                label={t("flags.value_schema")}
                value={schema}
                onChange={setSchema}
                onValidity={(ok) => setJsonOk((m) => ({ ...m, schema: ok }))}
              />
            )}
            {!schemaOn && f.value_schema !== null && (
              <p className="text-muted-foreground text-sm">{t("flags.value_schema_kept")}</p>
            )}
          </CardPanel>
        </Card>
      )}
      <Card>
        <CardHeader>
          <CardTitle>{t("flags.variants")}</CardTitle>
          <CardDescription>{t("flags.variants_help")}</CardDescription>
        </CardHeader>
        <CardPanel className="flex flex-col gap-3">
          <ol className="flex flex-col gap-3" aria-label={t("flags.variants")}>
            {variants.map((v, i) => {
              const label = t("flags.variant_n", { n: i + 1 });
              return (
                <li
                  key={ids[i]}
                  className="grid min-w-0 grid-cols-1 items-start sm:grid-cols-[12rem_minmax(0,1fr)_auto] gap-3 rounded-lg border p-3"
                >
                  <div className="flex flex-col gap-2">
                    <Input
                      aria-label={t("flags.variant_key_of", { label })}
                      className="font-mono"
                      value={v.key}
                      onChange={(e) => setAt(i, { ...v, key: e.target.value })}
                    />
                    <Input
                      aria-label={t("flags.variant_name_of", { label })}
                      placeholder={t("flags.variant_name")}
                      value={v.name ?? ""}
                      onChange={(e) => setAt(i, { ...v, name: e.target.value || undefined })}
                    />
                  </div>
                  <div className="flex flex-col gap-2">
                    <ValueInput
                      type={f.value_type}
                      label={t("flags.variant_value_of", { label })}
                      value={v.value}
                      members={enumValues}
                      onChange={(value) => setAt(i, { ...v, value })}
                      onValidity={(ok) => setJsonOk((m) => ({ ...m, [ids[i] as number]: ok }))}
                    />
                    <Input
                      aria-label={t("flags.variant_description_of", { label })}
                      placeholder={t("flags.variant_description")}
                      value={v.description ?? ""}
                      onChange={(e) => setAt(i, { ...v, description: e.target.value || undefined })}
                    />
                  </div>
                  <Button
                    size="icon-sm"
                    variant="ghost"
                    aria-label={t("flags.variant_remove", { label })}
                    disabled={variants.length <= 1}
                    onClick={() => {
                      setVariants((vs) => vs.filter((_, j) => j !== i));
                      setIds((xs) => xs.filter((_, j) => j !== i));
                    }}
                  >
                    <Trash2 aria-hidden />
                  </Button>
                </li>
              );
            })}
          </ol>
          <div className="flex items-center gap-3">
            <Button
              variant="outline"
              disabled={variants.length >= 20}
              onClick={() => {
                setIds((xs) => [...xs, nextId.current++]);
                setVariants((vs) => [
                  ...vs,
                  {
                    key: `variant-${vs.length + 1}`,
                    value:
                      f.value_type === "json"
                        ? {}
                        : f.value_type === "enum"
                          ? (enumValues?.[0] ?? "")
                          : f.value_type === "boolean"
                            ? false
                            : f.value_type === "string"
                              ? ""
                              : 0,
                  },
                ]);
              }}
            >
              <Plus aria-hidden />
              {t("flags.add_variant")}
            </Button>
            {problems.length > 0 && (
              <span role="alert" className="text-destructive-foreground text-sm">
                {problems.join(" · ")}
              </span>
            )}
            <Button
              className="ms-auto"
              disabled={problems.length > 0}
              loading={save.isPending}
              onClick={submit}
            >
              {t("common.save")}
            </Button>
          </div>
          {save.isError && (
            <p role="alert" className="text-destructive-foreground text-sm">
              {errorMessage(save.error)}
            </p>
          )}
        </CardPanel>
      </Card>
      <AlertDialog open={confirm} onOpenChange={setConfirm}>
        <AlertDialogPopup>
          <AlertDialogHeader>
            <AlertDialogTitle>{t("flags.remove_variants_title")}</AlertDialogTitle>
            <AlertDialogDescription>
              {t("flags.remove_variants_body", { keys: removed.join(", ") })}
            </AlertDialogDescription>
          </AlertDialogHeader>
          <AlertDialogFooter>
            <AlertDialogClose render={<Button variant="outline" />}>
              {t("common.cancel")}
            </AlertDialogClose>
            <Button
              variant="destructive"
              loading={save.isPending}
              onClick={() => save.mutate(input)}
            >
              {t("common.confirm")}
            </Button>
          </AlertDialogFooter>
        </AlertDialogPopup>
      </AlertDialog>
    </fieldset>
  );
}
