import { render, screen } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import { HideWhenEmpty, Page } from "@/components/page";
import { EmptyState } from "@/components/states";

const page = (state: "loading" | "empty" | "no-results" | "rows") => (
  <Page>
    <HideWhenEmpty>
      <button type="button">New thing</button>
    </HideWhenEmpty>
    {state === "empty" && (
      <EmptyState firstRun title="No things" action={<button type="button">New thing</button>} />
    )}
    {state === "no-results" && (
      <EmptyState
        firstRun
        variant="no-results"
        title="Nothing matches"
        action={<button type="button">Clear</button>}
      />
    )}
  </Page>
);

describe("HideWhenEmpty", () => {
  it("offers the create action once: the empty state's while the list is empty, else the header's", () => {
    const r = render(page("loading"));
    expect(screen.getAllByRole("button", { name: "New thing" })).toHaveLength(1);
    r.rerender(page("empty"));
    expect(screen.getAllByRole("button", { name: "New thing" })).toHaveLength(1);
    expect(
      screen.getByRole("button", { name: "New thing" }).closest("[data-slot=empty-state]"),
    ).toBeTruthy();
    // a no-results state is not a first run: the header keeps its button
    r.rerender(page("no-results"));
    expect(screen.getAllByRole("button", { name: "New thing" })).toHaveLength(1);
    r.rerender(page("rows"));
    expect(
      screen.getByRole("button", { name: "New thing" }).closest("[data-slot=empty-state]"),
    ).toBeNull();
  });
});
