import { render, screen, waitFor } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { useState } from "react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { AlertDialog, AlertDialogPopup, AlertDialogTitle } from "@/components/ui/alert-dialog";
import { Dialog, DialogPopup, DialogTitle } from "@/components/ui/dialog";
import { Menu, MenuItem, MenuPopup, MenuTrigger } from "@/components/ui/menu";
import { Sheet, SheetPopup } from "@/components/ui/sheet";

afterEach(() => vi.restoreAllMocks());

const popup = () => document.querySelector('[role="dialog"], [role="alertdialog"]');
const gone = () => waitFor(() => expect(popup()).toBeNull());
const focused = (el: Element) => waitFor(() => expect(document.activeElement).toBe(el));

/** A page that opens its dialog itself: no trigger, and a field that takes the focus. */
function Page({ kind, menu }: { kind: "dialog" | "alert" | "sheet"; menu?: boolean }) {
  const [open, setOpen] = useState(false);
  const field = <input aria-label="Name" autoFocus />;
  return (
    <>
      {menu ? (
        <Menu>
          <MenuTrigger>More</MenuTrigger>
          <MenuPopup>
            <MenuItem onClick={() => setOpen(true)}>Rename</MenuItem>
          </MenuPopup>
        </Menu>
      ) : (
        <button type="button" onClick={() => setOpen(true)}>
          Add
        </button>
      )}
      {kind === "dialog" && (
        <Dialog open={open} onOpenChange={setOpen}>
          <DialogPopup>
            {open && (
              <>
                <DialogTitle>Add</DialogTitle>
                {field}
              </>
            )}
          </DialogPopup>
        </Dialog>
      )}
      {kind === "alert" && (
        <AlertDialog open={open} onOpenChange={setOpen}>
          <AlertDialogPopup>
            <AlertDialogTitle>Add</AlertDialogTitle>
            {field}
          </AlertDialogPopup>
        </AlertDialog>
      )}
      {kind === "sheet" && (
        <Sheet open={open} onOpenChange={setOpen}>
          <SheetPopup aria-label="Add">{field}</SheetPopup>
        </Sheet>
      )}
    </>
  );
}

describe("the focus after a dialog closes", () => {
  it.each(["dialog", "alert", "sheet"] as const)("%s: back to the button", async (kind) => {
    const user = userEvent.setup();
    render(<Page kind={kind} />);
    const button = screen.getByRole("button", { name: "Add" });
    for (let i = 0; i < 2; i++) {
      await user.click(button);
      await focused(await screen.findByRole("textbox", { name: "Name" }));
      await user.keyboard("{Escape}");
      await gone();
      await focused(button);
    }
  });

  it("reopened while it closes, then closed: still the button", async () => {
    const user = userEvent.setup();
    render(<Page kind="dialog" />);
    const button = screen.getByRole("button", { name: "Add" });
    await user.click(button);
    await focused(await screen.findByRole("textbox", { name: "Name" }));

    // the exit runs until it is let go
    let end = () => {};
    const finished = new Promise<void>((r) => {
      end = r;
    });
    const running = { finished, pending: false, playState: "running" } as unknown as Animation;
    const exit = vi.spyOn(Element.prototype, "getAnimations").mockReturnValue([running]);
    await user.keyboard("{Escape}");
    await waitFor(() => expect(popup()?.hasAttribute("data-ending-style")).toBe(true));
    button.click();
    await focused(await screen.findByRole("textbox", { name: "Name" }));
    exit.mockReturnValue([]);
    end();
    await user.keyboard("{Escape}");
    await gone();
    await focused(button);
  });

  it("opened from a menu item: the menu's button", async () => {
    const user = userEvent.setup();
    render(<Page kind="dialog" menu />);
    const more = screen.getByRole("button", { name: "More" });
    await user.click(more);
    await user.click(await screen.findByRole("menuitem", { name: "Rename" }));
    await focused(await screen.findByRole("textbox", { name: "Name" }));
    await user.keyboard("{Escape}");
    await gone();
    await focused(more);
  });
});
