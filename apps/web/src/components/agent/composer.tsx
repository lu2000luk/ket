// The agent composer (07 §5.13): message, the page context chip, and for a new run the mode (Ask / Propose / Auto /
// Dry run, viewers Ask only, no Auto in production), Plan first and the Fast / Smart switch (always shown, OD-66).
// Enter sends, Shift+Enter breaks the line; Stop while the run works.
import { ArrowUp, FileCode2, ListChecks, MapPin, Square, X } from "lucide-react";
import { type FormEvent, type KeyboardEvent, useEffect, useRef, useState } from "react";
import { Button } from "@/components/ui/button";
import { SegmentedControl, SegmentedControlItem } from "@/components/ui/segmented-control";
import {
  Select,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { Textarea } from "@/components/ui/textarea";
import { Tip } from "@/components/ui/tooltip";
import {
  type AgentSettings,
  type ModelMode,
  type PageContext,
  prefs,
  type RunMode,
} from "@/lib/agent";
import { type MessageKey, t } from "@/lib/i18n";
import { cn } from "@/lib/utils";

export interface SendOptions {
  mode: RunMode;
  modelMode: ModelMode;
  planFirst: boolean;
  pageContext: PageContext | null;
}

const MODES: RunMode[] = ["ask", "propose", "auto", "dry_run"];

export function Composer({
  kind,
  onSend,
  onStop,
  working,
  sending,
  stopping,
  canWrite,
  production,
  settings,
  context,
  runMode,
  runModel,
  placeholder,
  seed,
  autoFocus,
  compact,
  attachment,
}: {
  /** `new` starts a run (mode and model pickers), `reply` messages the open one */
  kind: "new" | "reply";
  onSend: (text: string, opts: SendOptions) => void;
  onStop?: () => void;
  working?: boolean;
  sending?: boolean;
  stopping?: boolean;
  /** agent:write: modes other than Ask (OD-73) */
  canWrite: boolean;
  production: boolean;
  settings?: AgentSettings;
  context: PageContext | null;
  /** an open run's mode and model, shown read-only */
  runMode?: RunMode;
  runModel?: ModelMode;
  placeholder?: string;
  /** text put into the box from outside (a quick action) */
  seed?: { text: string; n: number };
  autoFocus?: boolean;
  /** the side panel: Plan first as an icon */
  compact?: boolean;
  /** what every message carries besides the text (an embedded helper's scratch or files, 08 §13) */
  attachment?: string;
}) {
  const [text, setText] = useState("");
  const [mode, setMode] = useState<RunMode>(canWrite ? "propose" : "ask");
  const [model, setModel] = useState<ModelMode>(() => prefs.modelMode());
  const [planFirst, setPlanFirst] = useState(false);
  const [withContext, setWithContext] = useState(true);
  const box = useRef<HTMLTextAreaElement>(null);

  useEffect(() => {
    if (!seed) return;
    setText(seed.text);
    box.current?.focus();
  }, [seed]);

  const modeOk = (m: RunMode) => (m === "ask" || canWrite) && !(m === "auto" && production);
  const effectiveMode = modeOk(mode) ? mode : canWrite ? "propose" : "ask";
  const modelOk = (m: ModelMode) => settings?.[m]?.available !== false;
  const noModel = !!settings && !modelOk("fast") && !modelOk("smart");
  const effectiveModel = modelOk(model) ? model : model === "smart" ? "fast" : "smart";
  const disabled = !text.trim() || sending || working || noModel;

  const submit = (e?: FormEvent) => {
    e?.preventDefault();
    if (disabled) return;
    onSend(text.trim(), {
      mode: effectiveMode,
      modelMode: effectiveModel,
      planFirst,
      pageContext: withContext ? context : null,
    });
    setText("");
  };

  const onKey = (e: KeyboardEvent<HTMLTextAreaElement>) => {
    if (e.key === "Enter" && !e.shiftKey && !e.nativeEvent.isComposing) {
      e.preventDefault();
      submit();
    }
  };

  const pickModel = (m: ModelMode) => {
    setModel(m);
    prefs.setModelMode(m);
  };

  return (
    <form
      onSubmit={submit}
      className="flex min-w-0 flex-col gap-2 rounded-xl border bg-background p-2 focus-within:border-ring"
    >
      {((context && withContext) || attachment) && (
        <div className="flex min-w-0 flex-wrap gap-1.5 px-1">
          {attachment && (
            <Tip label={t("agent.attachment_hint")}>
              <span className="inline-flex h-6 max-w-full items-center gap-1 rounded-md border bg-muted px-1.5 text-meta">
                <FileCode2 aria-hidden className="size-3 shrink-0 text-muted-foreground" />
                <span className="min-w-0 truncate">{attachment}</span>
              </span>
            </Tip>
          )}
          {context && withContext && (
            <span className="inline-flex h-6 max-w-full items-center gap-1 rounded-md border bg-muted ps-1.5 text-meta">
              <MapPin aria-hidden className="size-3 shrink-0 text-muted-foreground" />
              <span className="min-w-0 truncate">
                {t("agent.context", { route: context.route })}
              </span>
              <Tip label={t("agent.context_remove")}>
                <button
                  type="button"
                  aria-label={t("agent.context_remove")}
                  className="flex h-full items-center rounded-e-md px-1 text-muted-foreground outline-none hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring"
                  onClick={() => setWithContext(false)}
                >
                  <X aria-hidden className="size-3" />
                </button>
              </Tip>
            </span>
          )}
        </div>
      )}
      <Textarea
        ref={box}
        unstyled
        autoFocus={autoFocus}
        rows={2}
        value={text}
        maxLength={32_000}
        aria-label={t("agent.composer_label")}
        placeholder={
          placeholder ?? (kind === "new" ? t("agent.placeholder") : t("agent.placeholder_reply"))
        }
        className="[&_textarea]:max-h-48 [&_textarea]:min-h-11 [&_textarea]:resize-none [&_textarea]:bg-transparent [&_textarea]:px-1.5 [&_textarea]:py-1 [&_textarea]:text-body [&_textarea]:outline-none [&_textarea]:[field-sizing:content]"
        onChange={(e) => setText(e.target.value)}
        onKeyDown={onKey}
      />
      <div className="flex min-w-0 flex-wrap items-center gap-2">
        {kind === "new" ? (
          <>
            <Select
              items={MODES.map((m) => ({ value: m, label: t(`agent.mode.${m}` as MessageKey) }))}
              value={effectiveMode}
              onValueChange={(v) => v && setMode(v as RunMode)}
            >
              <SelectTrigger
                size="sm"
                aria-label={t("agent.mode")}
                className="w-auto min-w-0"
                title={t(`agent.mode_hint.${effectiveMode}` as MessageKey)}
              >
                <SelectValue />
              </SelectTrigger>
              <SelectPopup>
                {MODES.map((m) => (
                  <SelectItem key={m} value={m} disabled={!modeOk(m)}>
                    <span className="flex flex-col">
                      <span>{t(`agent.mode.${m}` as MessageKey)}</span>
                      <span className="text-meta text-muted-foreground">
                        {!canWrite && m !== "ask"
                          ? t("agent.viewer_only")
                          : m === "auto" && production
                            ? t("agent.auto_production")
                            : t(`agent.mode_hint.${m}` as MessageKey)}
                      </span>
                    </span>
                  </SelectItem>
                ))}
              </SelectPopup>
            </Select>
            {canWrite && (
              <Button
                type="button"
                size={compact ? "icon-sm" : "sm"}
                variant="ghost"
                aria-pressed={planFirst}
                aria-label={compact ? t("agent.plan_first") : undefined}
                tooltip={
                  compact
                    ? `${t("agent.plan_first")}: ${t("agent.plan_first_hint")}`
                    : t("agent.plan_first_hint")
                }
                className={cn("text-muted-foreground", planFirst && "bg-accent text-foreground")}
                onClick={() => setPlanFirst((v) => !v)}
              >
                <ListChecks aria-hidden className="size-4" />
                {!compact && t("agent.plan_first")}
              </Button>
            )}
            <SegmentedControl size="sm" aria-label={t("agent.model")} className="ms-auto">
              {(["fast", "smart"] as const).map((m) => {
                const s = settings?.[m];
                return (
                  <Tip
                    key={m}
                    disabled={!s}
                    label={
                      s?.available
                        ? t("agent.model_hint", {
                            mode: t(`agent.model.${m}`),
                            model: s.upstream_model ?? s.alias,
                          })
                        : t("agent.model_unavailable", {
                            mode: t(`agent.model.${m}`),
                            error: s?.error ?? "",
                          })
                    }
                  >
                    <SegmentedControlItem
                      aria-pressed={effectiveModel === m}
                      data-pressed={effectiveModel === m ? "" : undefined}
                      disabled={!modelOk(m)}
                      onClick={() => pickModel(m)}
                    >
                      {t(`agent.model.${m}` as MessageKey)}
                    </SegmentedControlItem>
                  </Tip>
                );
              })}
            </SegmentedControl>
          </>
        ) : (
          <span className="flex min-w-0 items-center gap-1.5 px-1 text-meta text-muted-foreground">
            {runMode && t(`agent.mode.${runMode}` as MessageKey)}
            {runModel && <span aria-hidden>·</span>}
            {runModel && t(`agent.model.${runModel}` as MessageKey)}
          </span>
        )}
        <div className={cn("flex items-center gap-2", kind === "reply" && "ms-auto")}>
          {working && onStop ? (
            <Button type="button" size="sm" variant="outline" onClick={onStop} loading={stopping}>
              <Square aria-hidden className="size-4" />
              {t("agent.stop")}
            </Button>
          ) : (
            <Button
              type="submit"
              size="icon-sm"
              aria-label={t("agent.send")}
              title={t("agent.send_hint")}
              disabled={disabled}
              loading={sending}
            >
              <ArrowUp aria-hidden className="size-4" />
            </Button>
          )}
        </div>
      </div>
    </form>
  );
}
