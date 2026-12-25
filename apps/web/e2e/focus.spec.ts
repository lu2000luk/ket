// The focus after a dialog closes, with the real exit animation: back to the button, also when the dialog was opened
// again while it closed (components/ui/return-focus.tsx).
import { expect, test } from "@playwright/test";
import { mock } from "./mock-page";
import { SHOTS } from "./shots.manifest";

for (const again of [false, true])
  test(`a dialog the page opens itself${again ? ", reopened while it closes," : ""} gives the focus back`, async ({
    page,
  }) => {
    const shot = SHOTS.find((s) => s.area === "nodes" && s.name === "list");
    if (!shot) throw new Error("no shot nodes/list");
    await mock(page, shot);
    await page.goto(shot.route);
    const add = page.getByRole("button", { name: "Add node", exact: true }).first();
    const field = page.getByRole("textbox", { name: "Name" });
    await add.click();
    await expect(field).toBeFocused();
    if (again) {
      const cdp = await page.context().newCDPSession(page);
      await cdp.send("Animation.enable");
      await cdp.send("Animation.setPlaybackRate", { playbackRate: 0.1 });
      await page.keyboard.press("Escape");
      await expect(page.locator('[data-slot="dialog-popup"][data-ending-style]')).toBeVisible();
      await add.evaluate((e) => (e as HTMLElement).click());
      await expect(field).toBeFocused();
      await cdp.send("Animation.setPlaybackRate", { playbackRate: 1 });
    }
    await page.keyboard.press("Escape");
    await expect(page.getByRole("dialog")).toHaveCount(0);
    await expect(add).toBeFocused();
  });
