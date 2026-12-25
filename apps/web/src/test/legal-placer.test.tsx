// The field placer (22 §14.5): boxes never leave their page, are placed without a pointer, and reach the server with
// their signer as its place in the order of signing.
import { fireEvent, render } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { useState } from "react";
import { describe, expect, it } from "vitest";
import { FieldPlacer } from "@/components/legal/placer";
import type { PlacedField } from "@/lib/legal";
import {
  freePlace,
  inside,
  moved,
  nudged,
  placed,
  resized,
  signatureBlocks,
} from "@/lib/legal-placer";
import { fieldsInput, newSigner, signerProblem, signersInput } from "@/lib/legal-signers";

const A4 = { w: 595, h: 842 };
const box = { x: 100, y: 200, w: 180, h: 44 };
const key = (k: string, o = {}) => ({ key: k, shiftKey: false, altKey: false, ...o });

describe("geometry", () => {
  it("keeps a box on its page", () => {
    expect(inside({ x: -5, y: 900, w: 5, h: 5000 }, A4)).toEqual({ x: 0, y: 0, w: 20, h: 842 });
    // down the page is less y
    expect(moved(box, 10, 30, A4)).toEqual({ ...box, x: 110, y: 170 });
    expect(moved(box, 9999, 9999, A4)).toEqual({ ...box, x: 415, y: 0 });
    // the top left corner stays while the lower right one is dragged
    const r = resized(box, 20, 10, A4);
    expect(r).toEqual({ x: 100, y: 190, w: 200, h: 54 });
    expect(r.y + r.h).toBe(box.y + box.h);
    expect(resized(box, 9999, -9999, A4)).toEqual({ x: 100, y: 236, w: 495, h: 8 });
    expect(placed({ x: 0, y: 421, w: 297.5, h: 421 }, A4)).toEqual({
      left: "0%",
      top: "0%",
      width: "50%",
      height: "50%",
    });
  });

  it("moves a box by keyboard: a point, ten with Shift, its size with Alt", () => {
    expect(nudged(box, key("ArrowUp"), A4)).toEqual({ ...box, y: 201 });
    expect(nudged(box, key("ArrowLeft", { shiftKey: true }), A4)).toEqual({ ...box, x: 90 });
    expect(nudged(box, key("ArrowRight", { altKey: true }), A4)).toEqual({ ...box, w: 181 });
    expect(nudged(box, key("a"), A4)).toBeNull();
  });

  it("puts new boxes beside the others", () => {
    const first = freePlace("signature", [], A4);
    const second = freePlace("signature", [first], A4);
    expect(second).not.toEqual(first);
    expect(first.x + first.w <= second.x || second.y + second.h <= first.y).toBe(true);
    const all = signatureBlocks(
      ["a", "b"],
      [{ signer: "a", kind: "signature", page: 1, ...box }],
      3,
      A4,
    );
    // a signed on page 1 already
    expect(all.slice(1).map((f) => [f.signer, f.kind, f.page])).toEqual([
      ["b", "signature", 3],
      ["b", "date_signed", 3],
    ]);
  });
});

describe("signers", () => {
  const cc = newSigner({ role: "cc", name: "Copy", email: "c@x.example" });
  const auto = newSigner({ role: "owner", member_id: "mem_1", auto: true });
  const customer = newSigner({ name: " Erika ", email: "e@x.example", access_code: "1234" });

  it("counts them in the order the server asks them", () => {
    const signers = [cc, auto, customer];
    const at = (signer: string, kind: PlacedField["kind"] = "signature") => ({
      signer,
      kind,
      page: 1,
      ...box,
    });
    expect(
      fieldsInput([at(auto.id), at(customer.id), at(cc.id), at("gone")], signers).map(
        (f) => f.signer,
      ),
    ).toEqual([2, 1]);
    expect(signersInput(signers)).toEqual([
      { role: "cc", name: "Copy", email: "c@x.example" },
      { role: "owner", member_id: "mem_1", auto: true },
      { role: "party", name: "Erika", email: "e@x.example", access_code: "1234" },
    ]);
  });

  it("says what is missing; a code the server hides is asked again when signers change", () => {
    expect(signerProblem(newSigner(), true)).toBe("name");
    expect(signerProblem(newSigner({ name: "A", email: "no" }), true)).toBe("email");
    expect(signerProblem({ ...customer, access_code: "1" }, true)).toBe("code");
    const saved = { ...customer, access_code: "", had_code: true };
    expect(signerProblem(saved, true)).toBe("code_again");
    expect(signerProblem(saved, false)).toBeNull();
    expect(signerProblem(auto, true)).toBeNull();
  });
});

function Placer({ onFields }: { onFields: (f: PlacedField[]) => void }) {
  const [fields, setFields] = useState<PlacedField[]>([]);
  const [signer, setSigner] = useState("s1");
  return (
    <FieldPlacer
      data={null}
      pages={[A4, A4]}
      signers={[
        { id: "s1", name: "Erika Muster", auto: false },
        { id: "s2", name: "Ada Lovelace", auto: true },
      ]}
      fields={fields}
      onChange={(f) => {
        setFields(f);
        onFields(f);
      }}
      signer={signer}
      onSigner={setSigner}
    />
  );
}

describe("the placer", () => {
  it("adds, moves, types a position and removes a box without a pointer", async () => {
    let now: PlacedField[] = [];
    const user = userEvent.setup();
    const v = render(<Placer onFields={(f) => (now = f)} />);
    // starts on the last page, where one signs
    expect(v.getByText("Page 2 of 2")).toBeTruthy();
    expect(v.getByText(/Erika Muster, Ada Lovelace/)).toBeTruthy();
    await user.click(v.getByRole("button", { name: "Signature" }));
    expect(now).toHaveLength(1);
    expect(now[0]).toMatchObject({ signer: "s1", kind: "signature", page: 2, required: true });
    const start = now[0];
    const b = v.getByRole("button", { name: /Signature.*Erika Muster/ });
    expect(b.getAttribute("aria-pressed")).toBe("true");
    b.focus();
    await user.keyboard("{ArrowRight}{Shift>}{ArrowDown}{/Shift}");
    expect(now[0]).toMatchObject({ x: start.x + 1, y: start.y - 10 });
    // from the top of the page
    fireEvent.change(v.getByRole("spinbutton", { name: "Top" }), { target: { value: "0" } });
    expect(now[0].y).toBe(A4.h - start.h);
    b.focus();
    await user.keyboard("{Delete}");
    expect(now).toEqual([]);
  });

  it("gives everybody a signature and a date at once, on the last page", async () => {
    let now: PlacedField[] = [];
    const user = userEvent.setup();
    const v = render(<Placer onFields={(f) => (now = f)} />);
    await user.click(v.getByRole("button", { name: "Previous page" }));
    const blocks = v.getByRole("button", { name: /signature blocks/i });
    await user.click(blocks);
    expect(now.map((f) => [f.signer, f.kind, f.page])).toEqual([
      ["s1", "signature", 2],
      ["s1", "date_signed", 2],
      ["s2", "signature", 2],
      ["s2", "date_signed", 2],
    ]);
    expect(v.getByText("Page 2 of 2")).toBeTruthy();
    expect(blocks.hasAttribute("disabled")).toBe(true);
  });
});
