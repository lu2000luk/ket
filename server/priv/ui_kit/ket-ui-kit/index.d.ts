// Types of @ket/ui-kit (19 §3): the props and actions each UI kind receives. The compiler type-checks items against
// this file (tsc, 19 §6.1 step 3); the dashboard editor's Monaco loads it for completion.
export interface LookTokens {
  scheme: "light" | "dark";
  accent: string;
  accentFg: string;
  surface: string;
  fg: string;
  muted: string;
  border: string;
  line: string;
  error: string;
  radius: number;
  font: string;
}
export interface UiEnv {
  locale: string;
  dir: "ltr" | "rtl";
  scheme: "light" | "dark";
  reducedMotion: boolean;
  device: "mobile" | "tablet" | "desktop";
  platform: "web" | "android";
}
export interface UiBase<S extends Record<string, string> = Record<string, string>> {
  look: LookTokens;
  strings: S;
  env: UiEnv;
  ket: { track(name: string, props?: Record<string, unknown>): void };
}
export interface ServedQuestion {
  id: string;
  type: string;
  text: string;
  description?: string;
  required?: boolean;
  options?: ReadonlyArray<{ id: string; label: string }>;
  settings?: Record<string, unknown>;
  [key: string]: unknown;
}
export interface ServedSurvey {
  id: string;
  key?: string;
  questions: ReadonlyArray<ServedQuestion>;
  [key: string]: unknown;
}
export interface KitInputProps<T = unknown> {
  question: ServedQuestion;
  value: T | undefined;
  onChange(v: T): void;
  onCommit(): void;
  error?: string;
  ids: { label: string; description: string; error: string };
  look: LookTokens;
  strings: Record<string, string>;
  env: UiEnv;
  kit?: SurveyKit;
}
export interface SurveyKit {
  kind: "kit";
  inputs: Record<string, () => Promise<{ default: unknown }>>;
  custom: Record<
    string,
    {
      load(): Promise<{ default: unknown }>;
      label?: string;
      settings_schema?: object;
      value_schema?: object;
    }
  >;
  render?(props: KitInputProps): unknown;
}
export interface SurveyUiProps extends UiBase {
  survey: ServedSurvey;
  step: number;
  answers: Record<string, unknown>;
  kit: SurveyKit;
  actions: {
    answer(id: string, value: unknown): void;
    next(): void;
    back(): void;
    submit(): Promise<void>;
    dismiss(): void;
  };
}
export interface ConsentUiProps extends UiBase {
  purposes: ReadonlyArray<{
    key: string;
    label: string;
    required: boolean;
    granted: boolean | null;
  }>;
  links: { policy?: string };
  actions: {
    grantAll(): Promise<void>;
    denyAll(): Promise<void>;
    save(granted: string[]): Promise<void>;
    openPreferences(): void;
  };
}
export interface FeedbackConfig {
  kinds: ReadonlyArray<string>;
  sentiment?: ReadonlyArray<string>;
  email?: boolean;
  screenshots?: boolean;
  [key: string]: unknown;
}
export interface FeedbackUiProps extends UiBase {
  config: FeedbackConfig;
  actions: {
    submit(item: {
      kind: string;
      text: string;
      sentiment?: string;
      email?: string;
      screenshot?: Blob;
    }): Promise<void>;
    captureScreenshot(opts?: { mask?: string }): Promise<Blob>;
    close(): void;
  };
}
export interface CrashDialogUiProps extends UiBase {
  crashId: string;
  summary: string;
  actions: { submit(r: { text: string; email?: string }): Promise<void>; close(): void };
}
export interface ServedMessage {
  title?: string;
  body?: string;
  image?: string;
  buttons?: ReadonlyArray<{ label: string; url?: string }>;
  custom?: Record<string, unknown>;
  kind?: string;
}
export interface InAppUiProps extends UiBase {
  message: ServedMessage;
  actions: {
    click(i: number): void;
    dismiss(): void;
    track(name: string, props?: Record<string, unknown>): void;
  };
}
export type MotionPreset =
  | "none"
  | "fade"
  | "slide"
  | "scale"
  | "spring-subtle"
  | "spring-bouncy"
  | "sheet"
  | (string & {});
/** A preset, or a tuned motion from the UI Kit curve editor (a cubic-bezier easing or a spring). */
export type MotionSpec =
  | MotionPreset
  | {
      preset?: MotionPreset;
      duration?: number;
      easing?: string;
      spring?: { stiffness?: number; damping?: number; mass?: number };
      /** ms between the children of `[data-ket-list]` elements */
      stagger?: number;
    };
export declare function springEasing(s?: {
  stiffness?: number;
  damping?: number;
  mass?: number;
}): [easing: string, ms: number];
export interface HtmlUi {
  kind: "html";
  html: string;
  behaviours: ReadonlyArray<{ default?: (props: unknown) => unknown }>;
}
export declare const KIT_RUNTIME: number;
export declare function htmlUi(html: string, behaviours?: HtmlUi["behaviours"]): HtmlUi;
export declare function kit(inputs: SurveyKit["inputs"], custom?: SurveyKit["custom"]): SurveyKit;
export declare function KitInput(props: KitInputProps & { kit?: SurveyKit }): unknown;
export interface LookInput {
  light: Partial<LookTokens>;
  dark: Partial<LookTokens>;
  scheme: "light" | "dark" | "auto";
  radius?: number;
  font?: string;
}
export interface MountOptions {
  target?: Element;
  sandbox?: "shadow" | "none";
  css?: string;
  look?: LookInput;
  strings?: Record<string, string>;
  env?: Partial<UiEnv>;
  props?: Record<string, unknown>;
  actions?: Record<string, (...args: never[]) => unknown>;
  track?(name: string, props?: Record<string, unknown>): void;
  modal?: boolean;
  motion?: { enter?: MotionSpec; exit?: MotionSpec };
  id?: string;
}
export interface MountedUi {
  root: HTMLElement;
  update(props: Record<string, unknown>): void;
  unmount(): Promise<void>;
}
export declare const presets: Record<string, readonly [Keyframe[], number, string] | null>;
export declare function animate(
  el: Element,
  preset: MotionSpec | undefined,
  out?: boolean,
  reduced?: boolean,
): Promise<void>;
export declare function get(scope: unknown, path: string): unknown;
export declare function test(expr: string, scope: unknown): boolean;
export declare function bindHtml(
  root: Element,
  html: string,
  props: Record<string, unknown>,
): (props: Record<string, unknown>) => void;
export declare function lookCss(look: LookInput | undefined, selector: string): string;
export declare function mountUi(ui: unknown, o: MountOptions): MountedUi;
