// KindLabel / kindOptions: the shown label and the select option come from one registry and cannot drift.
import { render } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import { KindLabel, kindLabel, kindOptions } from "@/components/kind-label";

describe("kind registry", () => {
  it("every select option renders the same label and logo as KindLabel", () => {
    for (const set of [
      "connector",
      "export",
      "git",
      "revenue",
      "sql_dialect",
      "var_type",
    ] as const) {
      for (const o of kindOptions(set)) {
        const { container, unmount } = render(<KindLabel set={set} value={o.value} />);
        expect(container.textContent).toBe(o.label);
        expect(!!container.querySelector("svg")).toBe(!!o.icon);
        unmount();
      }
    }
  });

  it("cases known values and passes unknown ones through", () => {
    expect(kindLabel("connector", "postgres")).toBe("PostgreSQL");
    expect(kindLabel("var_type", "json")).toBe("JSON");
    expect(kindLabel("alert_action", "msteams")).not.toBe("msteams");
    expect(kindLabel("connector", "fancydb")).toBe("fancydb");
  });
});
