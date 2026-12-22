// @ket/ui/dsr/react: React bindings of the data request form. The widget module loads with the first form.
import { type ButtonHTMLAttributes, type HTMLAttributes, useEffect, useRef } from "react";
import type { DataRequestOptions, DataRequestWidget } from "./types.ts";

export type { DataRequestOptions, DataRequestResult } from "./types.ts";

type FormOptions = Omit<DataRequestOptions, "container" | "trigger">;

/** The widget of `options`, made again when what it loads changes; callbacks and the token are always the latest. */
function useWidget(options: FormOptions, container: () => Element | null) {
  const latest = useRef(options);
  latest.current = options;
  const at = useRef(container);
  const widget = useRef<Promise<DataRequestWidget> | undefined>(undefined);
  const { url, locale, type, userToken } = options;
  const look = JSON.stringify(options.look ?? null);
  const signedIn = Boolean(userToken);
  useEffect(() => {
    let gone = false;
    const w = import("./widget.ts").then((m) => {
      if (gone) return { open() {}, close() {}, destroy() {} };
      return m.createDataRequestForm({
        url,
        locale,
        type,
        look: JSON.parse(look) ?? undefined,
        container: at.current() ?? undefined,
        userToken: signedIn
          ? async () => {
              const t = latest.current.userToken;
              return typeof t === "function" ? t() : t;
            }
          : undefined,
        onOpen: () => latest.current.onOpen?.(),
        onClose: () => latest.current.onClose?.(),
        onSubmit: (r) => latest.current.onSubmit?.(r),
      });
    });
    widget.current = w;
    return () => {
      gone = true;
      void w.then((x) => x.destroy());
    };
  }, [url, locale, type, look, signedIn]);
  return widget;
}

/** The form where it is rendered. */
export function DataRequestForm({
  url,
  userToken,
  locale,
  type,
  look,
  onSubmit,
  ...div
}: Omit<FormOptions, "onOpen" | "onClose"> &
  Omit<HTMLAttributes<HTMLDivElement>, "onSubmit" | "children">) {
  const ref = useRef<HTMLDivElement>(null);
  useWidget({ url, userToken, locale, type, look, onSubmit }, () => ref.current);
  return <div {...div} ref={ref} />;
}

/** A button that opens the form as a dialog. */
export function DataRequestButton({
  url,
  userToken,
  locale,
  requestType,
  look,
  onOpen,
  onClose,
  onRequest,
  onClick,
  children = "Privacy request",
  ...button
}: Omit<FormOptions, "type" | "onSubmit"> & {
  /** The request type to preselect. */
  requestType?: string;
  /** After the request was sent. */
  onRequest?: DataRequestOptions["onSubmit"];
} & ButtonHTMLAttributes<HTMLButtonElement>) {
  const widget = useWidget(
    { url, userToken, locale, type: requestType, look, onOpen, onClose, onSubmit: onRequest },
    () => null,
  );
  return (
    <button
      type="button"
      aria-haspopup="dialog"
      {...button}
      onClick={(e) => {
        onClick?.(e);
        if (!e.defaultPrevented) void widget.current?.then((w) => w.open());
      }}
    >
      {children}
    </button>
  );
}
