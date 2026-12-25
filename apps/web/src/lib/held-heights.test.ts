import { afterEach, expect, it } from "vitest";
import { forgetHeights, holdHeights } from "./held-heights";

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

it("keeps no path or search readable, and a sign-out forgets it all", async () => {
  history.pushState(null, "", "/acme/app/production/users?q=ada@example.com");
  const root = document.createElement("main");
  document.body.append(root);
  const stop = holdHeights(root);
  root.innerHTML = busy;
  await tick();
  root.querySelector("[aria-busy]")?.replaceWith(document.createElement("table"));
  await new Promise((r) => setTimeout(r, 350));
  stop();
  const kept = localStorage.getItem("ket:heights");
  expect(kept).toBeTruthy();
  expect(kept).not.toMatch(/ada|example|users|acme/);
  forgetHeights();
  expect(localStorage.getItem("ket:heights")).toBeNull();
});

it("nothing came last time: no box and no gap this time, and an unknown height is marked", async () => {
  history.pushState(null, "", "/acme/app/production/flags/flg_1");
  const root = document.createElement("main");
  document.body.append(root);
  let stop = holdHeights(root);
  root.innerHTML = busy;
  await tick();
  const first = root.querySelector<HTMLElement>("[aria-busy]") as HTMLElement;
  // the sections below it wait for it (styles.css `.shows-in-order`)
  expect(first.dataset.unmeasured).toBe("");
  first.remove();
  await new Promise((r) => setTimeout(r, 350));
  stop();

  root.innerHTML = busy;
  stop = holdHeights(root);
  const second = root.querySelector<HTMLElement>("[aria-busy]") as HTMLElement;
  expect(second.style.display).toBe("none");
  expect(second.dataset.unmeasured).toBeUndefined();
  // it shows again once it answered
  second.removeAttribute("aria-busy");
  await tick();
  expect(second.style.display).toBe("");
  stop();

  // a sibling page may well have something there
  history.pushState(null, "", "/acme/app/production/flags/flg_2");
  root.innerHTML = busy;
  stop = holdHeights(root);
  expect(root.querySelector<HTMLElement>("[aria-busy]")?.style.display).toBe("");
  stop();
});

it("placeholders side by side that answer one after the other keep their total", async () => {
  history.pushState(null, "", "/acme/app/production/settings/rules");
  const root = document.createElement("main");
  document.body.append(root);
  const two = '<div aria-busy="true" data-h="100"></div><div aria-busy="true" data-h="100"></div>';
  // stacked from the top
  const flow = () => {
    for (const el of root.children as Iterable<HTMLElement>)
      el.getBoundingClientRect = () => {
        const height = el.style.height ? Number.parseFloat(el.style.height) : Number(el.dataset.h);
        const at = el.previousElementSibling?.getBoundingClientRect().bottom ?? 0;
        return { top: at, bottom: at + height, height } as DOMRect;
      };
  };
  root.innerHTML = two;
  flow();
  let stop = holdHeights(root);
  const answer = (h: string) => {
    const done = document.createElement("section");
    done.dataset.h = h;
    root.querySelector("[aria-busy]")?.replaceWith(done);
    flow();
  };
  answer("180");
  await tick();
  answer("60");
  await tick();
  await new Promise((r) => setTimeout(r, 350));
  stop();

  root.innerHTML = two;
  flow();
  stop = holdHeights(root);
  const all = [...root.children].reduce((n, el) => n + el.getBoundingClientRect().height, 0);
  expect(all).toBe(240);
  // each its own: the first one answered while the second still waited
  expect((root.firstElementChild as HTMLElement).style.height).toBe("180px");
  stop();

  // together, one block for each
  localStorage.clear();
  root.innerHTML = two;
  flow();
  stop = holdHeights(root);
  answer("180");
  answer("60");
  await tick();
  await new Promise((r) => setTimeout(r, 350));
  stop();
  root.innerHTML = two;
  flow();
  stop = holdHeights(root);
  const each = [...root.children].map((el) => (el as HTMLElement).style.height);
  expect(each).toEqual(["180px", "60px"]);
  stop();

  // into three blocks: only their total is known, and the one that still waits takes what the other left
  localStorage.clear();
  root.innerHTML = two;
  flow();
  stop = holdHeights(root);
  answer("180");
  answer("60");
  const third = document.createElement("section");
  third.dataset.h = "20";
  root.append(third);
  flow();
  await tick();
  await new Promise((r) => setTimeout(r, 350));
  stop();
  root.innerHTML = two;
  flow();
  stop = holdHeights(root);
  expect((root.lastElementChild as HTMLElement).style.height).toBe("160px");
  answer("180");
  await tick();
  expect((root.lastElementChild as HTMLElement).style.height).toBe("80px");
  stop();
});
