import { fireEvent, render, screen } from "@testing-library/react";
import { useState } from "react";
import { describe, expect, it } from "vitest";
import { TextField } from "./fields";
import { parseValue, valueText } from "./filters";

function ListInput() {
  const [v, setV] = useState<unknown>([]);
  return (
    <>
      <TextField label="Values" value={valueText(v)} onChange={(s) => setV(parseValue("in", s))} />
      <output>{JSON.stringify(v)}</output>
    </>
  );
}

describe("<TextField> over a parsed value", () => {
  it("keeps a typed comma and decimal point while focused", () => {
    render(<ListInput />);
    const input = screen.getByRole("textbox", { name: "Values" }) as HTMLInputElement;
    input.focus();
    fireEvent.change(input, { target: { value: "free," } });
    expect(input.value).toBe("free,");
    fireEvent.change(input, { target: { value: "free, 1." } });
    expect(input.value).toBe("free, 1.");
    fireEvent.change(input, { target: { value: "free, 1.5, 007" } });
    expect(screen.getByText('["free",1.5,"007"]')).toBeTruthy();
    fireEvent.blur(input);
    expect(input.value).toBe("free, 1.5, 007");
  });

  it("numbers that do not round-trip stay strings", () => {
    expect(parseValue("eq", "12345678901234567890")).toBe("12345678901234567890");
    expect(parseValue("eq", "42")).toBe(42);
  });
});
