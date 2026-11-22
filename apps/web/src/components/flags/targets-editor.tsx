// Individual targets (05 §2.1, §4.4 step 6): unit ids per variant, inline up to 1000 in total; larger lists go up
// as target sets through `flags.upload_targets` (10,000 ids per call, chunked here).
import { Upload } from "lucide-react";
import { useEffect, useState } from "react";
import { Badge } from "@/components/ui/badge";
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
import { Label } from "@/components/ui/label";
import { Radio, RadioGroup } from "@/components/ui/radio-group";
import { Textarea } from "@/components/ui/textarea";
import { useApi, useOpMutation } from "@/lib/api";
import { parseIds, type TargetList } from "@/lib/flags";
import { formatNumber, t } from "@/lib/i18n";
import { errorMessage, toast } from "@/lib/toast";

export const MAX_INLINE = 1000;
const CHUNK = 10_000;

export const inlineCount = (targets: Record<string, TargetList>) =>
  Object.values(targets).reduce((a, v) => a + (Array.isArray(v) ? v.length : 0), 0);

function IdList({
  label,
  ids,
  onChange,
}: {
  label: string;
  ids: string[];
  onChange: (ids: string[]) => void;
}) {
  const [text, setText] = useState(ids.join("\n"));
  useEffect(() => {
    setText((cur) => (parseIds(cur).join("\n") === ids.join("\n") ? cur : ids.join("\n")));
  }, [ids]);
  return (
    <Textarea
      aria-label={label}
      className="font-mono"
      rows={Math.min(8, Math.max(2, ids.length + 1))}
      placeholder={t("flags.targets_placeholder")}
      spellCheck={false}
      value={text}
      onChange={(e) => {
        setText(e.target.value);
        onChange(parseIds(e.target.value));
      }}
    />
  );
}

export function TargetsEditor({
  envId,
  flagKey,
  variants,
  targets,
  onChange,
  uploadDisabled,
}: {
  envId: string;
  flagKey: string;
  variants: string[];
  targets: Record<string, TargetList>;
  onChange: (targets: Record<string, TargetList>) => void;
  /** uploads write right away, so they wait until the draft is saved or discarded */
  uploadDisabled: boolean;
}) {
  const [upload, setUpload] = useState<string | null>(null);
  const total = inlineCount(targets);

  function setIds(v: string, ids: string[]) {
    const next = { ...targets };
    if (ids.length) next[v] = ids;
    else delete next[v];
    onChange(next);
  }

  return (
    <div className="flex flex-col gap-4">
      {variants.map((v) => {
        const cur = targets[v];
        const label = t("flags.targets_of", { variant: v });
        return (
          <div key={v} className="flex flex-col gap-1">
            <div className="flex items-center gap-2">
              <span className="font-mono text-sm">{v}</span>
              {cur && !Array.isArray(cur) && (
                <Badge variant="info">
                  {t("flags.targets_set", { count: formatNumber(cur.count ?? 0) })}
                </Badge>
              )}
              <Button
                size="xs"
                variant="ghost"
                className="ms-auto"
                disabled={uploadDisabled}
                title={uploadDisabled ? t("flags.upload_save_first") : undefined}
                onClick={() => setUpload(v)}
              >
                <Upload aria-hidden />
                {t("flags.upload_list", { variant: v })}
              </Button>
            </div>
            {cur && !Array.isArray(cur) ? (
              <Button
                size="xs"
                variant="outline"
                className="self-start"
                onClick={() => setIds(v, [])}
              >
                {t("flags.targets_clear_set")}
              </Button>
            ) : (
              <IdList label={label} ids={cur ?? []} onChange={(ids) => setIds(v, ids)} />
            )}
          </div>
        );
      })}
      <p
        className={
          total > MAX_INLINE
            ? "text-destructive-foreground text-sm"
            : "text-muted-foreground text-sm"
        }
        role={total > MAX_INLINE ? "alert" : undefined}
      >
        {t("flags.targets_total", { total: formatNumber(total), max: formatNumber(MAX_INLINE) })}
      </p>
      <UploadDialog
        envId={envId}
        flagKey={flagKey}
        variant={upload}
        onClose={() => setUpload(null)}
      />
    </div>
  );
}

function UploadDialog({
  envId,
  flagKey,
  variant,
  onClose,
}: {
  envId: string;
  flagKey: string;
  variant: string | null;
  onClose: () => void;
}) {
  const api = useApi();
  const [text, setText] = useState("");
  const [header, setHeader] = useState(false);
  const [mode, setMode] = useState<"replace" | "add">("replace");
  const [progress, setProgress] = useState<number | null>(null);
  const ids = parseIds(header ? text.split("\n").slice(1).join("\n") : text);

  // the last chunk commits through useOpMutation so the flag queries refresh
  const commit = useOpMutation<{ count: number }>("flags.upload_targets");

  async function send() {
    try {
      let uploadId: string | undefined;
      const chunks: string[][] = [];
      for (let i = 0; i < ids.length; i += CHUNK) chunks.push(ids.slice(i, i + CHUNK));
      for (const [i, chunk] of chunks.entries()) {
        setProgress(i * CHUNK);
        const input = {
          env_id: envId,
          key: flagKey,
          variant: variant ?? "",
          ids: chunk,
          mode,
          commit: i === chunks.length - 1,
          ...(uploadId ? { upload_id: uploadId } : {}),
        };
        if (i === chunks.length - 1) await commit.mutateAsync(input);
        else
          uploadId = (await api.op<{ upload_id: string }>("flags.upload_targets", input)).upload_id;
      }
      toast.success(t("flags.upload_done", { count: formatNumber(ids.length) }));
      setText("");
      onClose();
    } catch (e) {
      toast.error(e, t("flags.upload_failed"));
    } finally {
      setProgress(null);
    }
  }

  return (
    <Dialog open={variant !== null} onOpenChange={(o) => !o && onClose()}>
      <DialogPopup className="max-w-xl">
        <DialogHeader>
          <DialogTitle>{t("flags.upload_title", { variant: variant ?? "" })}</DialogTitle>
          <DialogDescription>{t("flags.upload_body")}</DialogDescription>
        </DialogHeader>
        <DialogPanel className="flex flex-col gap-4">
          <input
            type="file"
            accept=".csv,.txt,text/csv,text/plain"
            aria-label={t("flags.upload_file")}
            className="text-sm"
            onChange={async (e) => {
              const file = e.target.files?.[0];
              if (file) setText(await file.text());
            }}
          />
          <Textarea
            aria-label={t("flags.upload_ids")}
            className="font-mono"
            rows={8}
            spellCheck={false}
            value={text}
            onChange={(e) => setText(e.target.value)}
          />
          <Label className="flex items-center gap-2">
            <Checkbox checked={header} onCheckedChange={(c) => setHeader(c === true)} />
            {t("flags.upload_header")}
          </Label>
          <RadioGroup
            aria-label={t("flags.upload_mode")}
            className="flex flex-row gap-4"
            value={mode}
            onValueChange={(m) => setMode(m as "replace" | "add")}
          >
            <Label className="flex items-center gap-2">
              <Radio value="replace" />
              {t("flags.upload_replace")}
            </Label>
            <Label className="flex items-center gap-2">
              <Radio value="add" />
              {t("flags.upload_add")}
            </Label>
          </RadioGroup>
          <p className="text-muted-foreground text-sm" aria-live="polite">
            {progress === null
              ? t("flags.upload_count", { count: formatNumber(ids.length) })
              : t("flags.upload_progress", {
                  done: formatNumber(progress),
                  count: formatNumber(ids.length),
                })}
          </p>
          {commit.isError && (
            <p role="alert" className="text-destructive-foreground text-sm">
              {errorMessage(commit.error)}
            </p>
          )}
        </DialogPanel>
        <DialogFooter>
          <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
          <Button onClick={send} disabled={ids.length === 0} loading={progress !== null}>
            {t("flags.upload_submit")}
          </Button>
        </DialogFooter>
      </DialogPopup>
    </Dialog>
  );
}
