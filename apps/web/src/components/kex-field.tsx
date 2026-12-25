// A KEX expression over a known set of variables (a forward rule's filter, a share's row filter): the Monaco editor
// with those variables as completions, the error the server found marked at its place, and one status line that is
// always there, so an error never moves what is below it.
import { type ReactNode, useMemo } from "react";
import { CodeEditor } from "@/components/editor";
import { cn } from "@/lib/utils";

export interface KexError {
  message: string;
  line?: number;
  col?: number;
}

/** `line 1, column 5: message` and `1:5: message` (what the server writes) as a marker. */
export function kexError(message: string | null | undefined): KexError | null {
  if (!message) return null;
  const m = /(?:line (\d+), column (\d+)|(?:^|\s)(\d+):(\d+)):\s*(.*)$/s.exec(message);
  return m ? { message: m[5], line: Number(m[1] ?? m[3]), col: Number(m[2] ?? m[4]) } : { message };
}

export function KexField({
  label,
  value,
  onChange,
  variables,
  error,
  hint,
  disabled,
  className,
}: {
  label: string;
  value: string;
  onChange: (v: string) => void;
  /** name → type */
  variables?: Record<string, string>;
  error?: KexError | null;
  /** the status line while there is no error */
  hint?: ReactNode;
  disabled?: boolean;
  className?: string;
}) {
  const completions = useMemo(
    () => Object.entries(variables ?? {}).map(([name, detail]) => ({ label: name, detail })),
    [variables],
  );
  const markers = useMemo(
    () => (error ? [{ line: error.line ?? 1, col: error.col ?? 1, message: error.message }] : []),
    [error],
  );
  return (
    <div className={cn("flex w-full flex-col gap-1.5", className)}>
      <span className="font-medium text-muted-foreground text-sm/4">{label}</span>
      <div className="overflow-hidden rounded-lg border">
        <CodeEditor
          language="kex"
          label={label}
          value={value}
          onChange={onChange}
          readOnly={disabled}
          bare
          grow={{ min: 2 * 18 + 16, max: 12 * 18 + 16 }}
          completions={completions}
          markers={markers}
        />
      </div>
      <p
        role={error ? "alert" : undefined}
        title={error?.message}
        className={cn(
          "min-h-4 truncate text-meta",
          error ? "text-destructive-foreground" : "text-muted-foreground",
        )}
      >
        {error?.message ?? hint}
      </p>
    </div>
  );
}
