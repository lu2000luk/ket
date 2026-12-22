import type { Look } from "../look.ts";

export interface DataRequestResult {
  /** `check_email`: the requester must confirm by email first; `received`: done. */
  status: "check_email" | "received";
  /** The `dss_` id. */
  submission: string;
}

export interface DataRequestOptions {
  /** The form's address: `https://<ket>/p/v1/dsr/<org>/<project>/<form>`. */
  url: string;
  /** Where the form goes, an element or a selector. Without one the form is a dialog. */
  container?: Element | string;
  /** Elements that open the dialog when clicked, an element or a selector (also for elements added later). */
  trigger?: Element | string;
  /** A user token your server signed: the form then does not ask who the person is. */
  userToken?: string | (() => string | undefined | Promise<string | undefined>);
  /** Default: the page's `lang`, then the browser's languages. */
  locale?: string;
  /** The request type to preselect, e.g. `erase`. */
  type?: string;
  /** Over the form's own look: `scheme`, `accent`, `background`, `contrast`, `radius`, `font`. */
  look?: Pick<Look, "scheme" | "accent" | "background" | "contrast" | "radius" | "font">;
  onOpen?(): void;
  onClose?(): void;
  /** After the request was sent. */
  onSubmit?(result: DataRequestResult): void;
}

export interface DataRequestWidget {
  open(): void;
  close(): void;
  /** Removes the widget and its listeners. */
  destroy(): void;
}
