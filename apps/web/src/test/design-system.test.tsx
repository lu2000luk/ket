// The design-system building blocks (DESIGN.md "Building blocks") and the redesigned shell and overview.
import { render, screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { describe, expect, it, vi } from "vitest";
import { toCsv } from "@/components/charts/chart-frame";
import { perBucket } from "@/components/dashboards/widgets";
import {
  type Column,
  DataGrid,
  load,
  nextRow,
  pagingStatus,
  pagingTotal,
} from "@/components/data-grid";
import { rangeBounds } from "@/components/filter-bar";
import { Delta, deltaOf, KpiCard } from "@/components/kpi";
import { pageLabel } from "@/components/shell/app-shell";
import { StatusBadge, toneOf } from "@/components/status-badge";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

describe("pure helpers", () => {
  it("deltaOf compares with the previous period", () => {
    expect(deltaOf(120, 100)).toBeCloseTo(0.2);
    expect(deltaOf(80, 100)).toBeCloseTo(-0.2);
    expect(deltaOf(0, 0)).toBe(0);
    expect(deltaOf(5, 0)).toBeNull();
    expect(deltaOf(5, null)).toBeNull();
  });

  it("nextRow steps j/k and arrows within bounds", () => {
    expect(nextRow("j", -1, 3)).toBe(0);
    expect(nextRow("j", 2, 3)).toBe(2);
    expect(nextRow("k", 0, 3)).toBe(0);
    expect(nextRow("ArrowUp", 2, 3)).toBe(1);
    expect(nextRow("End", 0, 3)).toBe(2);
    expect(nextRow("x", 0, 3)).toBeNull();
    expect(nextRow("j", 0, 0)).toBeNull();
  });

  it("rangeBounds gives the window, the previous one and the interval", () => {
    const now = Date.parse("2026-11-24T12:00:00Z");
    const b = rangeBounds("24h", now);
    expect(b).toEqual({
      from: "2026-11-23T12:00:00.000Z",
      to: "2026-11-24T12:00:00.000Z",
      prevFrom: "2026-11-22T12:00:00.000Z",
      prevTo: "2026-11-23T12:00:00.000Z",
      interval: "hour",
    });
    expect(rangeBounds("30d", now).interval).toBe("day");
  });

  it("toCsv quotes cells with commas, quotes and newlines", () => {
    expect(
      toCsv(
        ["a", "b"],
        [
          ["x,y", 'say "hi"'],
          [null, 3],
        ],
      ),
    ).toBe('a,b\r\n"x,y","say ""hi"""\r\n,3');
  });

  it("perBucket sums per bucket and skips rows without one", () => {
    const rows = [
      { b: "2026-11-24T00:00:00Z", v: 2 },
      { b: "2026-11-23T00:00:00Z", v: 1 },
      { b: "2026-11-24T00:00:00Z", v: 3 },
      { b: null, v: 99 },
    ];
    expect(
      perBucket(
        rows,
        (r) => r.b,
        (r) => r.v,
      ),
    ).toEqual({ xs: [1_795_392_000, 1_795_478_400], ys: [1, 5] });
  });

  it("pageLabel names the deepest nav area of the path", () => {
    expect(pageLabel("/acme/app/production", "/acme/app/production")).toBe("Overview");
    expect(pageLabel("/acme/app/production/events/live", "/acme/app/production")).toBe(
      "Live events",
    );
    expect(pageLabel("/acme/app/production/flags/x", "/acme/app/production")).toBe("Flags");
    expect(pageLabel("/account", "/acme/app/production")).toBeNull();
  });
});

describe("StatusBadge and Delta", () => {
  it("always shows the label next to the dot", () => {
    render(<StatusBadge status="rolled_back" />);
    const b = screen.getByText("rolled back").closest("[data-slot=status-badge]");
    expect(b?.getAttribute("data-tone")).toBe("warning");
    expect(toneOf("whatever")).toBe("neutral");
  });

  it("spells out the sign of a delta", () => {
    const { container, rerender } = render(<Delta delta={0.123} />);
    expect(container.textContent).toContain("+12.3%");
    rerender(<Delta delta={-0.5} higherIsBetter={false} />);
    expect(container.textContent).toContain("−50%");
    expect(container.querySelector(".text-success-foreground")).toBeTruthy();
    rerender(<Delta delta={null} />);
    expect(container.textContent).toContain("No previous period");
  });
});

interface Row {
  id: string;
  name: string;
  n: number;
}
const cols: Column<Row>[] = [
  { id: "name", header: "Name", cell: (r) => r.name },
  { id: "n", header: "Count", numeric: true, unit: "ms", cell: (r) => r.n },
  { id: "extra", header: "Extra", cell: () => "x" },
];
const rows: Row[] = [
  { id: "a", name: "Alpha", n: 1 },
  { id: "b", name: "Beta", n: 2 },
  { id: "c", name: "Gamma", n: 3 },
];

describe("DataGrid", () => {
  it("moves the row focus with j/k and opens with Enter", async () => {
    const user = userEvent.setup();
    const open = vi.fn();
    render(
      <DataGrid label="Things" columns={cols} rows={rows} rowKey={(r) => r.id} onOpen={open} />,
    );
    const table = screen.getByRole("table", { name: "Things" });
    expect(within(table).getByRole("columnheader", { name: "Count (ms)" })).toBeTruthy();
    const body = within(table).getAllByRole("row").slice(1);
    body[0].focus();
    await user.keyboard("j");
    expect(document.activeElement).toBe(body[1]);
    await user.keyboard("j");
    await user.keyboard("k");
    expect(document.activeElement).toBe(body[1]);
    await user.keyboard("{Enter}");
    expect(open).toHaveBeenCalledWith(rows[1]);
    await user.click(within(body[2]).getByText("Gamma"));
    expect(open).toHaveBeenLastCalledWith(rows[2]);
  });

  it("hides a column from the column menu and keeps the choice", async () => {
    const user = userEvent.setup();
    const { unmount } = render(
      <DataGrid id="t1" label="Things" columns={cols} rows={rows} rowKey={(r) => r.id} />,
    );
    await user.click(screen.getByRole("button", { name: "Columns" }));
    await user.click(await screen.findByRole("menuitemcheckbox", { name: "Extra" }));
    await waitFor(() => expect(screen.queryByRole("columnheader", { name: "Extra" })).toBeNull());
    unmount();
    render(<DataGrid id="t1" label="Things" columns={cols} rows={rows} rowKey={(r) => r.id} />);
    expect(screen.queryByRole("columnheader", { name: "Extra" })).toBeNull();
    localStorage.removeItem("ket:grid:t1");
  });

  it("toggles density and shows the empty row", async () => {
    const user = userEvent.setup();
    const { container } = render(
      <DataGrid label="Things" columns={cols} rows={[]} rowKey={(r) => r.id} empty="Nothing yet" />,
    );
    expect(screen.getByText("Nothing yet")).toBeTruthy();
    await user.click(screen.getByRole("button", { name: "Compact rows" }));
    expect(container.querySelector(".density-compact")).toBeTruthy();
    expect(screen.getByRole("button", { name: "Comfortable rows" })).toBeTruthy();
  });

  it("drops malformed saved choices instead of crashing the render", () => {
    for (const raw of ["null", "5", '{"hidden":"x","density":"huge"}', "{bad"]) {
      localStorage.setItem("ket:grid:bad", raw);
      expect(load("bad")).toEqual({});
    }
    localStorage.setItem("ket:grid:bad", "null");
    render(<DataGrid id="bad" label="Things" columns={cols} rows={rows} rowKey={(r) => r.id} />);
    expect(screen.getByText("Alpha")).toBeTruthy();
    localStorage.removeItem("ket:grid:bad");
  });

  it("does not claim empty when there are no rows and no loading, and can hide its controls", () => {
    render(
      <DataGrid
        label="Things"
        columns={cols}
        rows={undefined}
        rowKey={(r) => r.id}
        empty="Nothing yet"
        controls={false}
      />,
    );
    expect(screen.queryByText("Nothing yet")).toBeNull();
    expect(screen.queryByRole("button", { name: "Compact rows" })).toBeNull();
  });
});

describe("DataGrid paging", () => {
  const many = (n: number, from = 0): Row[] =>
    Array.from({ length: n }, (_, i) => ({ id: `r${from + i}`, name: `Row ${from + i}`, n: i }));

  it("pagingStatus: showing N of M, loaded with more, end of list, nothing for one page", () => {
    expect(pagingStatus(50, 1234, true, 1)).toBe("Showing 50 of 1,234");
    expect(pagingStatus(50, null, true, 1)).toBe("50 loaded, more available");
    expect(pagingStatus(120, 120, false, 3)).toBe("End of list, 120 rows");
    expect(pagingStatus(10, 10, false, 1)).toBeNull();
    expect(pagingTotal({ fetchNextPage: () => {}, data: { pages: [{ total: 7 }] } })).toBe(7);
    expect(pagingTotal({ fetchNextPage: () => {}, data: { pages: [{}] } })).toBeNull();
  });

  it("says how many rows there are and loads the next page from the keyboard button", async () => {
    const user = userEvent.setup();
    const fetchNextPage = vi.fn();
    const paging = {
      hasNextPage: true,
      isFetchingNextPage: false,
      fetchNextPage,
      data: { pages: [{ total: 120 }] },
    };
    const { rerender } = render(
      <DataGrid
        label="Things"
        columns={cols}
        rows={many(50)}
        rowKey={(r) => r.id}
        paging={paging}
      />,
    );
    expect(screen.getByText("Showing 50 of 120")).toBeTruthy();
    await user.click(screen.getByRole("button", { name: "Load more" }));
    expect(fetchNextPage).toHaveBeenCalled();
    // loading rows at the end while the next page is on its way
    const { container } = render(
      <DataGrid
        label="Loading"
        columns={cols}
        rows={many(50)}
        rowKey={(r) => r.id}
        paging={{ ...paging, isFetchingNextPage: true }}
      />,
    );
    expect(container.querySelectorAll("[data-slot=grid-loading]").length).toBe(3);
    // the last page: the end of the list is confirmed
    rerender(
      <DataGrid
        label="Things"
        columns={cols}
        rows={many(120)}
        rowKey={(r) => r.id}
        paging={{ ...paging, hasNextPage: false, data: { pages: [{ total: 120 }, {}, {}] } }}
      />,
    );
    expect(screen.getByText("End of list, 120 rows")).toBeTruthy();
    expect(screen.queryByRole("button", { name: "Load more" })).toBeNull();
  });

  it("windows a long list: only the rows in view are in the DOM", () => {
    const { container } = render(
      <DataGrid
        label="Long"
        columns={cols}
        rows={many(1000)}
        rowKey={(r) => r.id}
        maxHeight="400px"
        paging={{ hasNextPage: false, fetchNextPage: () => {}, data: { pages: [{}] } }}
      />,
    );
    const rendered = container.querySelectorAll("tr[data-row]").length;
    expect(rendered).toBeGreaterThan(0);
    expect(rendered).toBeLessThan(200);
    expect(screen.getByRole("table", { name: "Long" }).getAttribute("aria-rowcount")).toBe("1001");
  });

  it("a failed next page stops auto-loading and offers Retry", async () => {
    const user = userEvent.setup();
    const fetchNextPage = vi.fn();
    localStorage.setItem("ket:grid:failed", JSON.stringify({ paging: "pages" }));
    render(
      <DataGrid
        id="failed"
        label="Failed"
        columns={cols}
        rows={many(10)}
        rowKey={(r) => r.id}
        pageSize={20}
        paging={{
          hasNextPage: true,
          isFetchingNextPage: false,
          isFetchNextPageError: true,
          fetchNextPage,
          data: { pages: [{}] },
        }}
      />,
    );
    expect(screen.getByText("Couldn't load more rows")).toBeTruthy();
    expect(fetchNextPage).not.toHaveBeenCalled();
    await user.click(screen.getByRole("button", { name: "Retry" }));
    expect(fetchNextPage).toHaveBeenCalledTimes(1);
    localStorage.removeItem("ket:grid:failed");
  });

  it("a windowed grid keeps one tab stop on a rendered row", () => {
    const { container } = render(
      <DataGrid
        label="Tabs"
        columns={cols}
        rows={many(1000)}
        rowKey={(r) => r.id}
        maxHeight="400px"
        paging={{ hasNextPage: false, fetchNextPage: () => {}, data: { pages: [{}] } }}
      />,
    );
    expect(container.querySelectorAll('tr[data-row][tabindex="0"]').length).toBe(1);
  });

  it("classic pages: a per-grid choice, Previous / Next over pageSize rows, fetching past the loaded ones", async () => {
    const user = userEvent.setup();
    const fetchNextPage = vi.fn();
    render(
      <DataGrid
        id="paged"
        label="Paged"
        columns={cols}
        rows={many(30)}
        rowKey={(r) => r.id}
        pageSize={20}
        paging={{
          hasNextPage: true,
          isFetchingNextPage: false,
          fetchNextPage,
          data: { pages: [{ total: 45 }] },
        }}
      />,
    );
    await user.click(screen.getByRole("button", { name: "Show pages" }));
    expect(screen.getByText("1–20 of 45")).toBeTruthy();
    expect(screen.getByText("Row 19")).toBeTruthy();
    expect(screen.queryByText("Row 20")).toBeNull();
    expect(screen.getByRole("button", { name: "Previous page" }).hasAttribute("disabled")).toBe(
      true,
    );
    await user.click(screen.getByRole("button", { name: "Next page" }));
    expect(screen.getByText("21–40 of 45")).toBeTruthy();
    expect(screen.getByText("Row 29")).toBeTruthy();
    // page 2 needs rows 30..39, which are not loaded yet
    await waitFor(() => expect(fetchNextPage).toHaveBeenCalled());
    expect(load("paged")).toEqual({ paging: "pages" });
    await user.click(screen.getByRole("button", { name: "Infinite scroll" }));
    expect(load("paged")).toEqual({ paging: "scroll" });
    localStorage.removeItem("ket:grid:paged");
  });
});

describe("KpiCard", () => {
  it("says the query failed instead of showing no previous period", () => {
    render(<KpiCard label="Events" value={undefined} previous={undefined} error />);
    expect(screen.getByText("Couldn't load")).toBeTruthy();
  });

  it("shows no delta line when the page offers no comparison", () => {
    const { container, rerender } = render(<KpiCard label="Events" value={5} />);
    expect(container.textContent).not.toContain("No previous period");
    rerender(<KpiCard label="Events" value={5} previous={null} />);
    expect(container.textContent).toContain("No previous period");
  });
});

const aiPerms = ["events:read", "ai:read", "flags:read"];
const aiMe = () =>
  me({
    orgs: [org("acme", [project("app", [env("production", "production")], aiPerms)])],
  });

describe("overview (KPI strip drives the chart, URL-synced range)", () => {
  it("selecting a KPI and a range writes them to the URL", async () => {
    const api = mockApi({
      requests: signedIn(aiMe()),
      ops: {
        // only KPIs with a series drive the chart: the bucketed call gives events one
        "events.volume": (i) => ({
          rows: [
            {
              event: "a",
              count: 5,
              users: 1,
              bucket:
                (i as { interval?: string }).interval === "total" ? null : "2026-11-23T00:00:00Z",
            },
          ],
        }),
        "ai_spend.query": () => ({
          rows: [{ window_start: "2026-11-23T00:00:00Z", requests: 4, cost_micros: 1_500_000 }],
        }),
      },
    });
    const { findByRole, router, user } = renderRoute("/acme/app/production", { api });
    const tile = await findByRole("button", { name: /AI requests/ });
    expect((await findByRole("button", { name: /^Events/ })).getAttribute("aria-pressed")).toBe(
      "true",
    );
    await user.click(tile);
    await waitFor(() =>
      expect(router.state.location.search).toMatchObject({ metric: "ai_requests" }),
    );
    expect(tile.getAttribute("aria-pressed")).toBe("true");

    await user.click(await findByRole("button", { name: "Time range: Last 7 days" }));
    await user.click(await findByRole("menuitem", { name: "Last 30 days" }));
    await waitFor(() => expect(router.state.location.search).toMatchObject({ range: "30d" }));
    // the top events list follows the range
    await waitFor(() =>
      expect(
        api.calls.some(
          (c) =>
            c.name === "events.volume" &&
            (c.input as { interval?: string; from?: string }).interval === "total" &&
            !!(c.input as { from?: string }).from,
        ),
      ).toBe(true),
    );
  });

  it("the env pill and breadcrumb name the env and page", async () => {
    const api = mockApi({
      requests: signedIn(),
      ops: { "flags.list": () => ({ flags: [], next: null }) },
    });
    const { findByRole } = renderRoute("/acme/app/production/flags", { api });
    const crumbs = await findByRole("navigation", { name: "Breadcrumb" });
    expect(within(crumbs).getByText("Flags").getAttribute("aria-current")).toBe("page");
    expect(within(crumbs).getByRole("link", { name: "Production" })).toBeTruthy();
  });

  it("[ collapses the sidebar to the rail and back", async () => {
    const api = mockApi({ requests: signedIn(), ops: { "events.volume": () => ({ rows: [] }) } });
    const { findByRole, user } = renderRoute("/acme/app/staging", { api });
    await findByRole("heading", { name: "Staging overview" });
    const before = (await findByRole("button", { name: /(Collapse|Expand) sidebar/ })).getAttribute(
      "aria-label",
    );
    await user.keyboard("[[");
    await waitFor(() =>
      expect(
        screen
          .getByRole("button", { name: /(Collapse|Expand) sidebar/ })
          .getAttribute("aria-label"),
      ).not.toBe(before),
    );
    localStorage.removeItem("ket:panel:sidebar");
  });
});
