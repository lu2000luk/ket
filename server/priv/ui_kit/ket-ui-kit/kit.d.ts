// Types of kit.js for the JS tests (the compiled items use index.d.ts); not shipped to items.
import type { KitInputProps, ServedQuestion, SurveyKit } from "./index.d.ts";

type Args = { question: ServedQuestion } & Partial<KitInputProps> & Record<string, unknown>;
type Handle = { update(p: Args): void; unmount(): void };
export declare function kit(
  inputs: Record<string, () => Promise<{ default: unknown }>>,
  custom?: Record<string, { load(): Promise<{ default: unknown }>; [k: string]: unknown }>,
  mount?: (c: unknown, el: Element, p: KitInputProps) => Handle,
): SurveyKit & { fallback?: (el: Element, p: KitInputProps) => Handle };
export declare function setSurvey(p: Record<string, unknown> | null): void;
export declare function kitProps(p: Args): KitInputProps;
export declare function loaderOf(k: unknown, type: string): (() => Promise<unknown>) | null;
export declare function mountKitInput(
  el: Element,
  p: Args,
  mount?: (c: unknown, el: Element, p: KitInputProps) => Handle,
): Handle;
