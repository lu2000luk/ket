export type FieldType =
  | "string"
  | "number"
  | "boolean"
  | "json"
  | "dateTime"
  | [value: string, label: string][]
  | { load: string };

/** One input of an action; `at` is where it goes: `path.<param>`, `query.<name>` or `body.<path>`. */
export interface Field {
  name: string;
  label: string;
  at: string;
  type: FieldType;
  required?: boolean;
  default?: unknown;
  description?: string;
  placeholder?: string;
}

/** One action of the piece; a `body` or `query` value `$projectId` is the connection's. */
export interface ActionSpec {
  name: string;
  displayName: string;
  description: string;
  method: string;
  path: string;
  /** the array of the answer to return */
  root?: string;
  body?: Record<string, unknown>;
  query?: Record<string, unknown>;
  fields: Field[];
}

/** Where a dropdown gets its options. */
export interface ListSpec {
  path: string;
  root: string;
  label: string;
  value: string;
  limit: number;
}
