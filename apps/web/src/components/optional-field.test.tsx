import { render, screen } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { useState } from "react";
import { describe, expect, it } from "vitest";
import { guessDelimiter } from "@/components/data/csv-import";
import { OptionalField, OptionalFields } from "@/components/optional-field";

function Form({ initial = "" }: { initial?: string }) {
  const [note, setNote] = useState(initial);
  return (
    <form aria-label="f">
      <OptionalFields>
        <OptionalField label="Note" set={note !== ""}>
          <input aria-label="Note" value={note} onChange={(e) => setNote(e.target.value)} />
        </OptionalField>
        <OptionalField label="Ref">
          <input aria-label="Ref" name="ref" defaultValue="R-1" />
        </OptionalField>
      </OptionalFields>
    </form>
  );
}

describe("OptionalField", () => {
  it("hides the field behind a chip until it is opened, then focuses it", async () => {
    const user = userEvent.setup();
    render(<Form />);
    expect(screen.queryByRole("textbox", { name: "Note" })).toBeNull();
    await user.click(screen.getByRole("button", { name: "Add Note" }));
    const input = screen.getByRole("textbox", { name: "Note" });
    expect(document.activeElement).toBe(input);
    expect(screen.queryByRole("button", { name: "Add Note" })).toBeNull();
    // the other field stays a chip
    expect(screen.getByRole("button", { name: "Add Ref" })).toBeTruthy();
  });

  it("shows a field that already has a value and keeps hidden defaults in the form data", () => {
    render(<Form initial="hello" />);
    expect(screen.getByRole("textbox", { name: "Note" })).toBeTruthy();
    const form = screen.getByRole("form", { name: "f" }) as HTMLFormElement;
    expect(new FormData(form).get("ref")).toBe("R-1");
  });
});

function Bool() {
  const [on, setOn] = useState(false);
  return (
    <OptionalField label="Pinned" onOpen={() => setOn(true)}>
      <input
        type="checkbox"
        aria-label="Pinned"
        checked={on}
        onChange={(e) => setOn(e.target.checked)}
      />
    </OptionalField>
  );
}

describe("OptionalField onOpen", () => {
  it("runs onOpen on the chip click, so a boolean option is set by that click", async () => {
    const user = userEvent.setup();
    render(<Bool />);
    await user.click(screen.getByRole("button", { name: "Add Pinned" }));
    expect((screen.getByRole("checkbox", { name: "Pinned" }) as HTMLInputElement).checked).toBe(
      true,
    );
  });
});

describe("guessDelimiter", () => {
  it("picks the most frequent delimiter of the header line, comma by default", () => {
    expect(guessDelimiter("id;name;plan\n1;a;b")).toBe(";");
    expect(guessDelimiter("id\tname\n1\ta")).toBe("\t");
    expect(guessDelimiter("id,name\n1;2;3;4")).toBe(",");
    expect(guessDelimiter("user_id\n42")).toBe(",");
    expect(guessDelimiter("")).toBe(",");
  });
});
