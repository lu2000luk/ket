// CSV of ids → static cohort (cohorts.import_csv): a file or pasted text, the id column (header name or index),
// delimiter, id type, and for an existing cohort replace or append. Shows accepted / duplicate / rejected lines.
import { useNavigate } from "@tanstack/react-router";
import { type FormEvent, useState } from "react";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { Button } from "@/components/ui/button";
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
import { Textarea } from "@/components/ui/textarea";
import { useOpMutation } from "@/lib/api";
import type { Cohort } from "@/lib/data";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";
import { errorMessage, toast } from "@/lib/toast";
import { Choice } from "./parts";

interface ImportResult {
  cohort: Cohort;
  accepted: number;
  duplicates: number;
  rejected: { line?: number; reason?: string }[];
  rejected_count: number;
}

// the server reads at most 8 MiB of JSON; leave room for the envelope
const MAX_CSV = 7 * 1024 * 1024;

export function CsvImportDialog({
  open,
  onOpenChange,
  projectId,
  base,
  cohort,
}: {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  projectId: string;
  base: string;
  /** an existing static cohort to replace or append to; omit to create one */
  cohort?: Cohort;
}) {
  const navigate = useNavigate();
  const [csv, setCsv] = useState("");
  const [idType, setIdType] = useState("app_user_id");
  const [chosenDelimiter, setDelimiter] = useState<string | null>(null);
  const delimiter = chosenDelimiter ?? guessDelimiter(csv);
  const [mode, setMode] = useState("replace");
  const [error, setError] = useState<string | null>(null);
  const [result, setResult] = useState<ImportResult | null>(null);
  const run = useOpMutation<ImportResult>("cohorts.import_csv", {
    onSuccess: (r) => {
      setResult(r);
      toast.success(t("csv.imported", { n: formatNumber(r.accepted) }));
    },
    onError: (e) => setError(errorMessage(e)),
  });

  async function pick(file: File | undefined) {
    if (!file) return;
    if (file.size > MAX_CSV) return setError(t("csv.too_big"));
    setCsv(await file.text());
  }

  function submit(e: FormEvent<HTMLFormElement>) {
    e.preventDefault();
    const f = new FormData(e.currentTarget);
    const column = String(f.get("column") ?? "").trim();
    if (!csv.trim()) return setError(t("csv.empty"));
    setError(null);
    setResult(null);
    run.mutate({
      project_id: projectId,
      csv,
      id_type: idType,
      delimiter,
      ...(column ? { column: /^\d+$/.test(column) ? Number(column) : column } : {}),
      ...(cohort
        ? { id: cohort.id, mode }
        : {
            name: String(f.get("name")),
            description: String(f.get("description") || "") || undefined,
          }),
    });
  }

  function close(o: boolean) {
    if (!o) {
      setCsv("");
      setError(null);
      setResult(null);
    }
    onOpenChange(o);
  }

  return (
    <Dialog open={open} onOpenChange={close}>
      <DialogPopup className="max-w-2xl">
        <form onSubmit={submit}>
          <DialogHeader>
            <DialogTitle>
              {cohort ? t("csv.title_into", { name: cohort.name }) : t("cohorts.import_csv")}
            </DialogTitle>
            <DialogDescription>{t("csv.body")}</DialogDescription>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-4">
            {!cohort && (
              <Field>
                <FieldLabel>{t("cohorts.name")}</FieldLabel>
                <Input name="name" required maxLength={200} />
              </Field>
            )}
            <Field>
              <FieldLabel>{t("csv.file")}</FieldLabel>
              <Input
                type="file"
                accept=".csv,text/csv,text/plain"
                onChange={(e) => void pick(e.target.files?.[0])}
              />
            </Field>
            <Field>
              <FieldLabel>{t("csv.text")}</FieldLabel>
              <Textarea
                rows={6}
                className="font-mono"
                value={csv}
                onChange={(e) => setCsv(e.target.value)}
                spellCheck={false}
                placeholder={"user_id\n42\n43"}
              />
            </Field>
            <div className="flex flex-wrap items-end gap-4">
              <Choice
                label={t("csv.id_type")}
                value={idType}
                onChange={setIdType}
                options={["app_user_id", "distinct_id", "user_id"].map((v) => ({
                  value: v,
                  label: t(`csv.id_${v}` as MessageKey),
                }))}
              />
              {cohort && (
                <Choice
                  label={t("csv.mode")}
                  value={mode}
                  onChange={setMode}
                  options={[
                    { value: "replace", label: t("csv.replace") },
                    { value: "append", label: t("csv.append") },
                  ]}
                />
              )}
            </div>
            <OptionalFields>
              {!cohort && (
                <OptionalField label={t("cohorts.description")}>
                  <Field>
                    <FieldLabel>{t("cohorts.description")}</FieldLabel>
                    <Input name="description" />
                  </Field>
                </OptionalField>
              )}
              <OptionalField label={t("csv.column")}>
                <Field className="w-40">
                  <FieldLabel>{t("csv.column")}</FieldLabel>
                  <Input name="column" placeholder="0" />
                  <FieldDescription>{t("csv.column_help")}</FieldDescription>
                </Field>
              </OptionalField>
              {/* the chip names the guessed delimiter, so a wrong guess is visible before importing */}
              <OptionalField
                label={`${t("csv.delimiter")}: ${t(delimiter === ";" ? "csv.semicolon" : delimiter === "	" ? "csv.tab" : "csv.comma")}`}
              >
                <Choice
                  label={t("csv.delimiter")}
                  value={delimiter}
                  onChange={setDelimiter}
                  options={[
                    { value: ",", label: t("csv.comma") },
                    { value: ";", label: t("csv.semicolon") },
                    { value: "\t", label: t("csv.tab") },
                  ]}
                />
              </OptionalField>
            </OptionalFields>
            {error && (
              <p role="alert" className="text-destructive-foreground text-sm">
                {error}
              </p>
            )}
            {result && (
              <div role="status" className="flex flex-col gap-1 text-sm">
                <p>
                  {t("csv.result", {
                    accepted: formatNumber(result.accepted),
                    duplicates: formatNumber(result.duplicates),
                    rejected: formatNumber(result.rejected_count),
                  })}
                </p>
                {result.rejected.length > 0 && (
                  <ul className="max-h-32 overflow-auto font-mono text-xs">
                    {result.rejected.map((r) => (
                      <li key={`${r.line}:${r.reason}`}>
                        {t("csv.line", { line: r.line ?? "?", reason: r.reason ?? "" })}
                      </li>
                    ))}
                  </ul>
                )}
              </div>
            )}
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="outline" />}>{t("common.close")}</DialogClose>
            {result && !cohort ? (
              <Button
                onClick={() => {
                  close(false);
                  void navigate({
                    href: `${base}/cohorts/${encodeURIComponent(result.cohort.id)}`,
                  });
                }}
              >
                {t("csv.open")}
              </Button>
            ) : (
              <Button type="submit" loading={run.isPending}>
                {t("csv.import")}
              </Button>
            )}
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}

/** The delimiter of the header line: the most frequent of tab, semicolon and comma (comma on a tie or none). */
export function guessDelimiter(csv: string): string {
  const line = csv.split("\n", 1)[0];
  const n = (c: string) => line.split(c).length - 1;
  return [",", ";", "\t"].reduce((best, c) => (n(c) > n(best) ? c : best), ",");
}
