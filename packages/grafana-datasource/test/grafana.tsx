// Fakes of the Grafana packages: the template service with Grafana's rules for `$name` and `${name:format}`, and
// plain form elements for the UI components.
import * as React from "react";

export const variables: Record<string, string | string[]> = {};
export const resources: { path: string; params?: Record<string, unknown> }[] = [];
export const answers: Record<string, unknown> = {};

type Format = string | ((value: unknown) => string);
export const getTemplateSrv = () => ({
  replace(text = "", scoped: Record<string, { value: unknown } | undefined> = {}, format?: Format) {
    return text.replace(/\$(\w+)|\$\{(\w+)(?::(\w+))?\}/g, (match, a, b, own) => {
      const value = scoped[a ?? b]?.value ?? variables[a ?? b];
      if (value === undefined) return match;
      if (typeof format === "function" && !own) return format(value);
      return Array.isArray(value) ? value.join(",") : String(value);
    });
  },
});

export class DataSourceVariableSupport {}
export class DataSourceWithBackend {
  variables?: unknown;
  async getResource(path: string, params?: Record<string, unknown>) {
    resources.push({ path, params });
    if (answers[path] instanceof Error) throw answers[path];
    return answers[path];
  }
}
export class DataSourcePlugin {}

type Any = Record<string, unknown> & { children?: React.ReactNode };
const Box = ({ children }: Any) => <div>{children}</div>;
export const InlineFieldRow = Box;
export const Field = ({ label, htmlFor, children }: Any) => (
  <div>
    <label htmlFor={htmlFor as string}>{label as string}</label>
    {children}
  </div>
);
export const InlineField = Field;
export const Alert = ({ title, children }: Any) => (
  <div role="alert">
    {title as string} {children}
  </div>
);
export const Input = ({ width: _, ...p }: Any) => <input {...p} />;
export const SecretInput = ({ isConfigured, onReset, width: _, ...p }: Any) =>
  isConfigured ? (
    <button type="button" onClick={onReset as () => void}>
      Reset
    </button>
  ) : (
    <input {...p} />
  );
export const SecretTextArea = ({ isConfigured: _, onReset: __, ...p }: Any) => <textarea {...p} />;
export const Switch = ({ value, ...p }: Any) => (
  <input type="checkbox" checked={value as boolean} {...p} />
);
export const InlineSwitch = Switch;
export const RadioButtonGroup = ({ options, onChange }: Any) => (
  <div>
    {(options as { label: string; value: string }[]).map((o) => (
      <button
        key={o.value}
        type="button"
        onClick={() => (onChange as (v: string) => void)(o.value)}
      >
        {o.label}
      </button>
    ))}
  </div>
);
type Opt = { value: string; label?: string };
export const Combobox = ({ id, options, value, onChange }: Any) => {
  const [items, setItems] = React.useState<Opt[]>([]);
  return (
    <div>
      <input
        id={id as string}
        value={(value as Opt | null)?.label ?? ""}
        onChange={async (e) =>
          setItems(await (options as (s: string) => Promise<Opt[]>)(e.currentTarget.value))
        }
      />
      {items.map((o) => (
        <button key={o.value} type="button" onClick={() => (onChange as (o: Opt) => void)(o)}>
          {o.label}
        </button>
      ))}
    </div>
  );
};
export const MultiCombobox = ({ id }: Any) => <input id={id as string} readOnly />;
export const TagsInput = MultiCombobox;
export const CodeEditor = ({ value, onBlur }: Any) => (
  <textarea
    aria-label="KetQL"
    defaultValue={value as string}
    onBlur={(e) => (onBlur as (v: string) => void)(e.currentTarget.value)}
  />
);
