// @ket/ui/feedback/react: React bindings of the feedback widget. The widget module loads on the first open.
import {
  type ButtonHTMLAttributes,
  type ReactNode,
  useCallback,
  useEffect,
  useRef,
  useState,
} from "react";
import { type Look, mergeLook } from "../look.ts";
import { strings } from "./i18n.ts";
import type { FeedbackClient } from "./types.ts";
import type { FeedbackWidget, OpenOptions, WidgetOptions } from "./widget.ts";

export type { Look } from "../look.ts";
export type { FeedbackClient, FeedbackInput, FeedbackResult, SentimentOption } from "./types.ts";
export type { OpenOptions, WidgetOptions } from "./widget.ts";

export interface UseFeedbackWidget {
  /** Opens the dialog; `{mode: "crash", links: {crashId}}` is the crash report dialog. */
  open(o?: OpenOptions): Promise<void>;
  close(): void;
  /** True while the dialog is shown. */
  isOpen: boolean;
}

/** A widget bound to `client`, created on the first `open()` and removed on unmount or when `client` changes. */
export function useFeedbackWidget(
  client: FeedbackClient,
  options?: WidgetOptions,
): UseFeedbackWidget {
  const [isOpen, setOpen] = useState(false);
  const ref = useRef<{ client: FeedbackClient; w: Promise<FeedbackWidget> } | undefined>(undefined);
  const opts = useRef(options);
  opts.current = options;
  useEffect(
    () => () => {
      const cur = ref.current;
      if (cur?.client !== client) return;
      ref.current = undefined;
      setOpen(false);
      void cur.w.then((w) => w.destroy());
    },
    [client],
  );
  const open = useCallback(
    async (o?: OpenOptions) => {
      if (ref.current?.client !== client)
        ref.current = {
          client,
          w: import("./widget.ts").then((m) =>
            m.createFeedbackWidget(client, {
              ...opts.current,
              onOpen() {
                setOpen(true);
                opts.current?.onOpen?.();
              },
              onClose() {
                setOpen(false);
                opts.current?.onClose?.();
              },
              onSubmit: (r, i) => opts.current?.onSubmit?.(r, i),
            }),
          ),
        };
      await (await ref.current.w).open(o);
    },
    [client],
  );
  const close = useCallback(() => void ref.current?.w.then((w) => w.close()), []);
  return { open, close, isOpen };
}

export interface FeedbackButtonProps extends ButtonHTMLAttributes<HTMLButtonElement> {
  client: FeedbackClient;
  /** Widget options (locale, kinds/options subsets, theme, …). */
  options?: WidgetOptions;
  /** The widget's look (colors, radius, font, texts, …): over the env's look from the dashboard, under `options.look`. */
  look?: Look;
  /** What each open starts with (kind, links, metadata, crash mode, …). */
  openWith?: OpenOptions;
  /** Default: the localized "Feedback". */
  children?: ReactNode;
}

/** A button that opens the feedback widget. */
export function FeedbackButton({
  client,
  options,
  look,
  openWith,
  children,
  onClick,
  ...rest
}: FeedbackButtonProps) {
  const w = useFeedbackWidget(
    client,
    look ? { ...options, look: mergeLook(look, options?.look) } : options,
  );
  return (
    <button
      type="button"
      aria-haspopup="dialog"
      aria-expanded={w.isOpen}
      {...rest}
      onClick={(e) => {
        onClick?.(e);
        if (!e.defaultPrevented) void w.open(openWith);
      }}
    >
      {children ?? strings(options?.locale ?? globalThis.navigator?.language).trigger}
    </button>
  );
}
