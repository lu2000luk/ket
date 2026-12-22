import { afterEach, expect, it } from "vitest";
import { holdHeights } from "./held-heights";

afterEach(() => {
  document.body.innerHTML = "";
  localStorage.clear();
});

const tick = () => new Promise((r) => setTimeout(r));
const busy = '<p>head</p><div aria-busy="true"></div><p>below</p>';

/** happy-dom lays nothing out: a block is as tall as its data-h */
const layout = (root: HTMLElement) => {
  for (const el of root.querySelectorAll<HTMLElement>("[data-h]"))
    el.getBoundingClientRect = () => ({ top: 0, bottom: Number(el.dataset.h) }) as DOMRect;
};

it("a placeholder takes the height its content had on the last visit", async () => {
  history.pushState(null, "", "/acme/app/production/users/usr_1?tab=flags");
  const root = document.createElement("main");
  document.body.append(root);
  let stop = holdHeights(root);
  root.innerHTML = busy;
  await tick();
  const first = root.querySelector<HTMLElement>("[aria-busy]") as HTMLElement;
  expect(first.style.height).toBe("");
  const table = document.createElement("table");
  table.dataset.h = "310";
  first.replaceWith(table);
  layout(root);
  await new Promise((r) => setTimeout(r, 350));
  stop();

  // the same page, and another user's
  for (const path of ["usr_1", "usr_2"]) {
    history.pushState(null, "", `/acme/app/production/users/${path}?tab=flags`);
    root.innerHTML = busy;
    stop = holdHeights(root);
    expect(root.querySelector<HTMLElement>("[aria-busy]")?.style.height).toBe("310px");
    stop();
  }
  // another tab has its own
  history.pushState(null, "", "/acme/app/production/users/usr_1?tab=privacy");
  root.innerHTML = busy;
  stop = holdHeights(root);
  expect(root.querySelector<HTMLElement>("[aria-busy]")?.style.height).toBe("");
  stop();
});
