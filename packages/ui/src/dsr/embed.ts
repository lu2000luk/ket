// The script snippet (`dsr_forms.embed_code`), served as /p/v1/dsr/widget.js: `data-form` is the form's address,
// `data-trigger` a selector whose elements open it as a dialog (else it goes where the tag is), `data-locale` and
// `data-type` as the options. `window.KetDataRequest.create(options)` is the same function for pages that pass a user token.
import { createDataRequestForm } from "./widget.ts";

const w = globalThis as { KetDataRequest?: { create: typeof createDataRequestForm } };
w.KetDataRequest ??= { create: createDataRequestForm };

const tag = document.currentScript as HTMLScriptElement | null;
const { form: url, trigger, locale, type } = tag?.dataset ?? {};
if (tag && url) {
  if (trigger) createDataRequestForm({ url, trigger, locale, type });
  else {
    const container = document.createElement("div");
    tag.before(container);
    createDataRequestForm({ url, container, locale, type });
  }
}
