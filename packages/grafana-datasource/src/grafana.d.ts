// The part of Grafana's packages the plugin uses, checked against @grafana/{data,runtime,ui} 11.6.16 and 13.4.0.
// The packages come from Grafana at run time and would add several hundred dependencies to the workspace.
declare module "@grafana/data" {
  import type { ComponentType } from "react";

  export interface DataQuery {
    refId: string;
    hide?: boolean;
    queryType?: string;
    datasource?: { type?: string; uid?: string } | null;
  }
  export interface DataSourceJsonData {}
  export interface DataSourceInstanceSettings<T extends DataSourceJsonData = DataSourceJsonData> {
    uid: string;
    type: string;
    name: string;
    url?: string;
    jsonData: T;
  }
  export type ScopedVars = Record<string, { text?: unknown; value: unknown } | undefined>;
  export abstract class DataSourceVariableSupport<_DSType> {
    getType(): string;
  }
  export interface DataSourceSettings<T extends DataSourceJsonData, S> {
    url: string;
    readOnly: boolean;
    jsonData: T;
    secureJsonData?: S;
    secureJsonFields: Record<string, boolean>;
  }
  export interface DataSourcePluginOptionsEditorProps<T extends DataSourceJsonData, S> {
    options: DataSourceSettings<T, S>;
    onOptionsChange: (options: DataSourceSettings<T, S>) => void;
  }
  export interface QueryEditorProps<DS, Q extends DataQuery, _T extends DataSourceJsonData> {
    datasource: DS;
    query: Q;
    onChange: (query: Q) => void;
    onRunQuery: () => void;
  }
  export class DataSourcePlugin<
    DS,
    Q extends DataQuery,
    T extends DataSourceJsonData,
    S = Record<string, never>,
  > {
    constructor(ds: new (settings: DataSourceInstanceSettings<T>) => DS);
    setConfigEditor(editor: ComponentType<DataSourcePluginOptionsEditorProps<T, S>>): this;
    setQueryEditor(editor: ComponentType<QueryEditorProps<DS, Q, T>>): this;
  }
}

declare module "@grafana/runtime" {
  import type { DataQuery, DataSourceInstanceSettings, DataSourceJsonData } from "@grafana/data";

  export class DataSourceWithBackend<Q extends DataQuery, T extends DataSourceJsonData> {
    constructor(settings: DataSourceInstanceSettings<T>);
    variables?: unknown;
    getResource<R = unknown>(path: string, params?: Record<string, unknown>): Promise<R>;
    applyTemplateVariables(query: Q, scopedVars: import("@grafana/data").ScopedVars): Q;
  }
  export function getTemplateSrv(): {
    replace(
      target?: string,
      scopedVars?: import("@grafana/data").ScopedVars,
      format?: string | ((value: unknown) => string),
    ): string;
  };
}

declare module "@grafana/ui" {
  import type { ChangeEvent, ComponentProps, JSX, ReactElement, ReactNode } from "react";

  type InputProps = Omit<ComponentProps<"input">, "width" | "value"> & {
    width?: number;
    value?: string | number | readonly string[];
  };
  type Secret = { isConfigured: boolean; onReset: () => void };
  type FieldProps = { label?: string; htmlFor?: string; children: ReactElement };

  export function Alert(p: {
    title: string;
    severity?: "error" | "warning" | "info";
    children?: ReactNode;
  }): JSX.Element;
  export function Input(p: InputProps): JSX.Element;
  export function SecretInput(p: InputProps & Secret): JSX.Element;
  export function SecretTextArea(p: ComponentProps<"textarea"> & Secret): JSX.Element;
  type SwitchProps = {
    id?: string;
    value?: boolean;
    disabled?: boolean;
    onChange?: (e: ChangeEvent<HTMLInputElement>) => void;
  };
  export function Switch(p: SwitchProps): JSX.Element;
  export function InlineSwitch(p: SwitchProps): JSX.Element;
  export function Field(p: FieldProps & { description?: string }): JSX.Element;
  export function InlineField(
    p: FieldProps & { labelWidth?: number; grow?: boolean; tooltip?: string },
  ): JSX.Element;
  export function InlineFieldRow(p: { children: ReactNode }): JSX.Element;
  export function RadioButtonGroup<T extends string>(p: {
    options: { label: string; value: T; description?: string }[];
    value?: T;
    onChange?: (value: T) => void;
    "aria-label"?: string;
  }): JSX.Element;
  export interface ComboboxOption<T extends string = string> {
    label?: string;
    value: T;
    description?: string;
  }
  type Options = ComboboxOption<string>[] | ((search: string) => Promise<ComboboxOption<string>[]>);
  export function Combobox(p: {
    id?: string;
    width?: number;
    placeholder?: string;
    createCustomValue?: boolean;
    options: Options;
    value?: string | ComboboxOption<string> | null;
    onChange: (option: ComboboxOption<string>) => void;
  }): JSX.Element;
  export function MultiCombobox(p: {
    id?: string;
    width?: number;
    placeholder?: string;
    options: Options;
    value?: string[];
    onChange: (options: ComboboxOption<string>[]) => void;
  }): JSX.Element;
  export function TagsInput(p: {
    id?: string;
    width?: number;
    placeholder?: string;
    tags?: string[];
    onChange: (tags: string[]) => void;
  }): JSX.Element;
  export enum CodeEditorSuggestionItemKind {
    Method = "method",
    Field = "field",
    Property = "property",
    Constant = "constant",
    Text = "text",
  }
  export interface CodeEditorSuggestionItem {
    label: string;
    kind?: CodeEditorSuggestionItemKind;
    detail?: string;
  }
  export function CodeEditor(p: {
    value: string;
    language: string;
    height?: string;
    showLineNumbers?: boolean;
    showMiniMap?: boolean;
    getSuggestions?: () => CodeEditorSuggestionItem[];
    onBlur?: (value: string) => void;
    onSave?: (value: string) => void;
  }): JSX.Element;
}
