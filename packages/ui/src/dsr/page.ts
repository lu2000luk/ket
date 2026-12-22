// The script of the hosted pages (14 §16.1), served as /p/v1/dsr/page.js: checks the form before it is sent, so chosen
// files are not lost to a round trip, and sends it once. Every page works without it.
import { busy, check, isBusy, show, watch } from "./check.ts";

for (const form of document.forms) {
  const main = form.dataset.limits !== undefined;
  if (main) watch(form);
  form.addEventListener("submit", (e) => {
    const errors = isBusy(form) ? null : main ? check(form) : {};
    if (!errors || Object.keys(errors).length) {
      e.preventDefault();
      if (errors) show(form, errors);
    } else busy(form, true);
  });
}
// back from the browser's cache: the button works again
addEventListener("pageshow", (e) => {
  if (e.persisted) for (const form of document.forms) busy(form, false);
});
