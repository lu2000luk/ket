// A KEX condition (05 §3): a growing textarea checked by `flags.validate_expression` 300 ms after typing stops (08 §2.4);
// "Expand" opens the multi-line editor (Monaco with the KEX grammar, lazy) across the form's width, 16 lines high and
// growing with the content up to 40, with the collapse toggle in its header.
import { Maximize2, Minimize2 } from "lucide-react";
import { useEffect, useRef, useState } from "react";
import { CodeEditor } from "@/components/editor";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Textarea } from "@/components/ui/textarea";
import { useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";

interface Validation {
  valid: boolean;
  locality: "local" | "server" | null;
  cohorts?: string[];
  errors: { line?: number; col?: number; message?: string; hint?: string | null }[];
}

export function useDebounced<T>(value: T, ms = 300): T {
  const [v, setV] = useState(value);
  useEffect(() => {
    const id = setTimeout(() => setV(value), ms);
    return () => clearTimeout(id);
  }, [value, ms]);
  return v;
}

export function LocalityBadge({ locality }: { locality: "local" | "server" | null | undefined }) {
  if (!locality) return null;
  return (
    <Badge variant={locality === "server" ? "info" : "secondary"}>
      {locality === "server" ? t("flags.locality_server") : t("flags.locality_local")}
    </Badge>
  );
}

// 16 to 40 lines of 18px plus the editor's 8px top and bottom padding
const EXPANDED = { min: 16 * 18 + 16, max: 40 * 18 + 16 };

export function KexInput({
  projectId,
  label,
  value,
  onChange,
  onValidity,
}: {
  projectId: string;
  label: string;
  value: string;
  onChange: (v: string) => void;
  onValidity?: (ok: boolean) => void;
}) {
  const [expanded, setExpanded] = useState(false);
  const expr = useDebounced(value.trim());
  const q = useOpQuery<Validation>(
    "flags.validate_expression",
    { project_id: projectId, expression: expr },
    { enabled: expr !== "", staleTime: Number.POSITIVE_INFINITY },
  );
  const result = expr === "" ? null : q.data;
  const error = result && !result.valid ? result.errors[0] : undefined;

  // reported only when it changes, so a parent may store it without a render loop; an unchecked (pending,
  // debouncing or failed) condition counts as not valid, so Review waits for the check
  const ok =
    value.trim() === ""
      ? true
      : expr !== value.trim() || q.isError || !result
        ? false
        : result.valid;
  const reported = useRef<boolean | null>(null);
  useEffect(() => {
    if (ok === reported.current) return;
    reported.current = ok;
    onValidity?.(ok);
  }, [ok, onValidity]);

  const id = `kex-${label.replace(/\W+/g, "-")}`;
  const toggle = (
    <Button
      size="icon-sm"
      variant="ghost"
      aria-label={expanded ? t("flags.collapse_editor") : t("flags.expand_editor")}
      aria-pressed={expanded}
      onClick={() => setExpanded((x) => !x)}
    >
      {expanded ? <Minimize2 aria-hidden /> : <Maximize2 aria-hidden />}
    </Button>
  );
  return (
    <div className="flex w-full min-w-0 flex-col gap-1">
      {expanded ? (
        <div className="flex w-full min-w-0 flex-col overflow-hidden rounded-lg border">
          <div className="flex h-8 items-center justify-between border-b bg-muted ps-3 pe-0.5">
            <span className="text-meta text-muted-foreground">KEX</span>
            {toggle}
          </div>
          <CodeEditor
            language="kex"
            label={label}
            value={value}
            onChange={onChange}
            bare
            grow={EXPANDED}
          />
        </div>
      ) : (
        <div className="flex items-start gap-2">
          {/* wraps and grows instead of scrolling sideways: the whole condition stays readable in a narrow column */}
          <Textarea
            aria-label={label}
            aria-describedby={`${id}-status`}
            aria-invalid={error ? true : undefined}
            className="flex-1 font-mono [&_textarea]:resize-none"
            rows={1}
            placeholder='user.props.plan == "pro"'
            spellCheck={false}
            value={value}
            onChange={(e) => onChange(e.target.value)}
          />
          {toggle}
        </div>
      )}
      <div
        id={`${id}-status`}
        className="flex min-h-5 items-center gap-2 text-xs"
        aria-live="polite"
      >
        {expr === "" ? (
          <span className="text-muted-foreground">{t("flags.expr_empty")}</span>
        ) : q.isError ? (
          <span className="text-destructive-foreground">{t("flags.expr_unchecked")}</span>
        ) : !result || expr !== value.trim() ? (
          <span className="text-muted-foreground">{t("flags.expr_checking")}</span>
        ) : result.valid ? (
          <>
            <span className="text-success-foreground">{t("flags.expr_valid")}</span>
            <LocalityBadge locality={result.locality} />
            {result.cohorts && result.cohorts.length > 0 && (
              <span className="text-muted-foreground">
                {t("flags.expr_cohorts", { cohorts: result.cohorts.join(", ") })}
              </span>
            )}
          </>
        ) : (
          <span role="alert" className="text-destructive-foreground">
            {error?.line !== undefined
              ? t("flags.expr_error_at", {
                  line: error.line,
                  col: error.col ?? 1,
                  message: error.message ?? "",
                })
              : error?.message}
            {error?.hint ? ` — ${error.hint}` : ""}
          </span>
        )}
      </div>
    </div>
  );
}
