// The ad spend column-map editor (22 §9.6, §27) against the mocked API: the fields with their modes, the live
// test-mapping preview (rows, errors, totals, blocking) and the edits it sends back.
import { QueryClientProvider } from "@tanstack/react-query";
import { render, screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { useState } from "react";
import { describe, expect, it } from "vitest";
import { ColumnMapEditor } from "@/components/ad-spend/column-map-editor";
import { type ColumnMap, isRequired, type MappingPreview, setField } from "@/lib/ad-spend";
import { ApiProvider } from "@/lib/api";
import { mockApi } from "@/test/api";
import { testQueryClient } from "@/test/render";

const preview = (over: Partial<MappingPreview> = {}): MappingPreview => ({
  input: "object_store",
  file: "exports/2026-11.csv",
  rows_read: 3,
  valid: 2,
  rejected: 1,
  rows: [
    {
      date: "2026-11-01",
      campaign_name: "Winter Sale",
      campaign_id: "name:Winter Sale",
      spend: 12.5,
      currency: "USD",
      clicks: 40,
      impressions: 900,
    },
    {
      date: "2026-11-02",
      campaign_name: "Winter Sale",
      campaign_id: "name:Winter Sale",
      spend: 8,
      currency: "EUR",
      clicks: 10,
      impressions: 300,
    },
  ],
  errors: [{ field: "spend", count: 1, samples: [{ line: 4, reason: "spend must be a number" }] }],
  date_range: { from: "2026-11-01", to: "2026-11-02" },
  currencies: ["EUR", "USD"],
  totals: [
    { currency: "EUR", spend: 8 },
    { currency: "USD", spend: 12.5 },
  ],
  blocking: true,
  error: null,
  ...over,
});

const START: ColumnMap = {
  fields: {
    date: { column: "day" },
    spend: { column: "cost" },
    campaign_name: { column: "campaign" },
  },
};

function Harness({
  kind = "object_store" as const,
  onMap,
}: {
  kind?: "object_store" | "table";
  onMap: (m: ColumnMap) => void;
}) {
  const [map, setMap] = useState<ColumnMap>(START);
  return (
    <ColumnMapEditor
      envId="env_1"
      kind={kind}
      source="bucket"
      value={map}
      onChange={(m) => {
        setMap(m);
        onMap(m);
      }}
    />
  );
}

function setup(kind: "object_store" | "table" = "object_store", result = preview()) {
  const api = mockApi({ ops: { "ad_spend_sources.test_mapping": () => result } });
  const maps: ColumnMap[] = [];
  render(
    <ApiProvider api={api}>
      <QueryClientProvider client={testQueryClient()}>
        <Harness kind={kind} onMap={(m) => maps.push(m)} />
      </QueryClientProvider>
    </ApiProvider>,
  );
  return { api, maps, user: userEvent.setup() };
}

describe("column-map editor", () => {
  it("shows the preview with rows, the per-field error, totals and the blocking notice", async () => {
    const { api } = setup();
    const section = await screen.findByRole("region", { name: "Preview" });
    await within(section).findByText("Fix the required fields before saving");
    expect(within(section).getByText(/3 rows read · 2 valid · 1 rejected/)).toBeTruthy();
    expect(within(section).getByText(/exports\/2026-11\.csv/)).toBeTruthy();
    expect(within(section).getByText("USD 12.5")).toBeTruthy();
    expect(within(section).getAllByText("Winter Sale")).toHaveLength(2);
    // the failing field carries the error inline too
    const spendRow = document.querySelector('[data-field="spend"]') as HTMLElement;
    expect(within(spendRow).getByText(/1 × spend must be a number/)).toBeTruthy();

    const call = api.calls.find((c) => c.name === "ad_spend_sources.test_mapping");
    expect(call?.input).toMatchObject({ env_id: "env_1", source: "bucket", column_map: START });
  });

  it("switches a field to a constant and re-runs the preview with the new map", async () => {
    const { api, maps, user } = setup();
    await screen.findByText(/3 rows read/);
    const row = document.querySelector('[data-field="currency"]') as HTMLElement;
    await user.click(within(row).getByRole("button", { name: "Value" }));
    await user.type(within(row).getByRole("textbox"), "USD");
    expect(maps.at(-1)?.fields?.currency).toEqual({ const: "USD" });
    await waitFor(() =>
      expect(
        api.calls.some(
          (c) =>
            c.name === "ad_spend_sources.test_mapping" &&
            (c.input as { column_map: ColumnMap }).column_map.fields?.currency !== undefined,
        ),
      ).toBe(true),
    );
  });

  it("offers SQL expressions only on table sources", async () => {
    setup("table", preview({ input: "table", file: null, blocking: false, errors: [] }));
    await screen.findByText(/3 rows read/);
    const row = document.querySelector('[data-field="spend"]') as HTMLElement;
    expect(within(row).getByRole("button", { name: "SQL" })).toBeTruthy();
    expect(screen.queryByText("Fix the required fields before saving")).toBeNull();
    expect(screen.queryByText("Date format")).toBeNull();
  });

  it("required fields and edits", () => {
    expect(isRequired("campaign_name", START)).toBe(true);
    const both = setField(START, "campaign_id", "column", "id");
    expect(isRequired("campaign_name", both)).toBe(false);
    expect(setField(both, "campaign_id", "none", "").fields?.campaign_id).toBeUndefined();
  });
});
