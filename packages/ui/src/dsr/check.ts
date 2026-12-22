// What the browser checks before a data request form is sent (14 §16): the same rules and texts as the server, on the
// HTML the server made, for the hosted page (page.ts) and the widget. `data-need` lists the request types that need a
// field, `data-for` the ones it is asked for, `data-limits` and `data-strings` come from the form.

/** Field key to error code (`error.<code>` of the form's strings). */
export type Errors = Record<string, string>;

const words = (el: HTMLElement, name: "need" | "for") => el.dataset[name]?.split(" ") ?? [];
const controls = (el: Element) =>
  el.querySelectorAll<HTMLInputElement | HTMLSelectElement | HTMLTextAreaElement>(
    "input,select,textarea",
  );
const field = (form: HTMLElement, key: string) =>
  form.querySelector<HTMLElement>(`[id="f-${key}"]`);

const values = (el: HTMLElement): string[] =>
  [...controls(el)]
    .flatMap((c) => {
      if (c instanceof HTMLInputElement && (c.type === "checkbox" || c.type === "radio"))
        return c.checked ? [c.value] : [];
      return [c.value.trim()];
    })
    .filter(Boolean);

/** Everything wrong with the form as it is filled in. */
export function check(form: HTMLFormElement): Errors {
  const errors: Errors = {};
  const data = new FormData(form);
  const type = String(data.get("type") ?? "");
  const limits = JSON.parse(form.dataset.limits || "{}") as {
    max_files?: number;
    max_file_bytes?: number;
  };
  if (field(form, "jurisdiction") && !data.get("jurisdiction")) errors.jurisdiction = "required";
  if (!type) errors.type = "invalid_option";
  let files = 0;
  for (const el of form.querySelectorAll<HTMLElement>("[data-need]")) {
    const key = el.id.slice(2);
    // without a type only the fields every type asks for can be judged
    if (el.dataset.for !== undefined && !words(el, "for").includes(type)) continue;
    const need = words(el, "need").filter(Boolean);
    const input = controls(el)[0];
    const list = input instanceof HTMLInputElement && input.files ? [...input.files] : [];
    files += list.length;
    if (!values(el).length && !list.length) {
      if (type ? need.includes(type) : need.length) errors[key] = "required";
    } else if (
      input?.type === "email" &&
      !/^[^\s<>@,;"]+@[^\s<>@,;"]+\.[^\s<>@,;".]+$/.test(input.value.trim())
    )
      errors[key] = "invalid_email";
    else if (list.some((f) => f.type && !(input as HTMLInputElement).accept.includes(f.type)))
      errors[key] = "file_type";
    else if (list.some((f) => f.size > (limits.max_file_bytes ?? Number.POSITIVE_INFINITY)))
      errors[key] = "file_size";
    else if (list.length && files > (limits.max_files ?? Number.POSITIVE_INFINITY))
      errors[key] = "file_count";
  }
  return errors;
}

/** Shows `errors` as the server does: a summary that links to each field, and the error at the field. */
export function show(form: HTMLFormElement, errors: Errors): void {
  const strings = JSON.parse(form.dataset.strings || "{}") as Record<string, string>;
  const text = (code: string) => strings[`error.${code}`] ?? strings["error.unavailable"] ?? code;
  for (const el of form.querySelectorAll<HTMLElement>(".field")) clear(el);
  const summary = form.querySelector<HTMLElement>(".summary");
  if (!summary) return;
  summary.replaceChildren();
  // in the order of the form
  const keys = [...form.querySelectorAll<HTMLElement>(".field")].map((el) => el.id.slice(2));
  const list = document.createElement("ul");
  for (const key of [
    ...keys.filter((k) => errors[k]),
    ...Object.keys(errors).filter((k) => !keys.includes(k)),
  ]) {
    const li = list.appendChild(document.createElement("li"));
    const el = field(form, key);
    if (!el) {
      li.textContent = text(errors[key]);
      continue;
    }
    const label = [...el.children].find((c) => /^(LABEL|LEGEND)$/.test(c.tagName));
    const name =
      label?.classList.contains("choice") === false
        ? (label.firstChild?.textContent ?? "").trim()
        : "";
    const a = li.appendChild(document.createElement("a"));
    a.href = `#${el.id}`;
    a.textContent = (name && name + (/[?!.:？]$/.test(name) ? " " : ": ")) + text(errors[key]);
    a.addEventListener("click", (e) => {
      e.preventDefault();
      controls(el)[0]?.focus();
    });
    mark(el, key, text(errors[key]));
  }
  if (!list.childElementCount) return;
  const h = summary.appendChild(document.createElement("h2"));
  h.textContent = strings["error.title"] ?? "";
  summary.append(list);
  summary.focus();
}

function mark(el: HTMLElement, key: string, message: string) {
  const p = document.createElement("p");
  p.className = "err";
  p.id = `e-${key}`;
  p.textContent = message;
  // after the label and the help, before the control
  const heads = [...el.children].filter((c) => c.matches("label:not(.choice),legend,p.hint"));
  if (heads.length) heads[heads.length - 1].after(p);
  else el.prepend(p);
  for (const c of controls(el)) {
    c.setAttribute("aria-invalid", "true");
    c.setAttribute(
      "aria-describedby",
      `${el.querySelector(`#h-${key}`) ? `h-${key} ` : ""}${p.id}`,
    );
  }
}

function clear(el: HTMLElement) {
  const p = el.querySelector(":scope>.err");
  if (!p) return;
  p.remove();
  el.removeAttribute("aria-invalid");
  for (const c of controls(el)) c.removeAttribute("aria-invalid");
}

/** An error goes away as soon as its field changes. */
export const watch = (form: HTMLFormElement): void => {
  for (const kind of ["input", "change"])
    form.addEventListener(kind, (e) => {
      const el = (e.target as Element).closest<HTMLElement>(".field");
      if (el) clear(el);
    });
};

/** Marks the submit button as working; a second click then sends nothing. */
export function busy(form: HTMLElement, on: boolean): void {
  for (const b of form.querySelectorAll("button"))
    if (on) b.setAttribute("aria-disabled", "true");
    else b.removeAttribute("aria-disabled");
}
export const isBusy = (form: HTMLElement): boolean =>
  form.querySelector("button[aria-disabled=true]") !== null;
