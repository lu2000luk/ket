// The builder's Ask bar and its state diff (15 §8.1) against the mocked API.
import { render, screen, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { describe, expect, it, vi } from "vitest";
import { ApiProvider } from "@/lib/api";
import { mockApi } from "@/test/api";
import { BuilderAskBar, stateDiff } from "./assist";

const current = {
  source: "events",
  filters: { all: [{ ref: "events.timestamp", op: "in_last", value: { n: 7, unit: "day" } }] },
  summarize: { measures: [{ fn: "count" }], bucket: { ref: "events.timestamp", unit: "day" } },
  limit: 100,
};

const proposed = {
  source: "events",
  joins: [{ relation: "events.user" }],
  filters: {
    all: [
      { ref: "events.event", op: "eq", value: "purchase" },
      { any: [{ ref: "events.timestamp", op: "in_last", value: { n: 1, unit: "month" } }] },
    ],
  },
  summarize: { measures: [{ fn: "count" }], group_by: [{ ref: "user.properties.country" }] },
  limit: 50,
};

describe("stateDiff", () => {
  it("lists added, removed and changed rows section by section, nested filters flattened", () => {
    expect(stateDiff(current, proposed)).toEqual([
      { kind: "added", section: "joins", text: "events.user" },
      {
        kind: "removed",
        section: "filters",
        text: 'events.timestamp in_last {"n":7,"unit":"day"}',
      },
      { kind: "added", section: "filters", text: "events.event eq purchase" },
      {
        kind: "added",
        section: "filters",
        text: 'events.timestamp in_last {"n":1,"unit":"month"}',
      },
      { kind: "added", section: "group_by", text: "user.properties.country" },
      { kind: "removed", section: "bucket", text: "events.timestamp day" },
      { kind: "changed", section: "limit", text: "100 → 50" },
    ]);
    expect(stateDiff(current, current)).toEqual([]);
  });

  it("counts repeated rows (two equal measures) one by one", () => {
    const one = { summarize: { measures: [{ fn: "count" }] } };
    const two = { summarize: { measures: [{ fn: "count" }, { fn: "count" }] } };
    expect(stateDiff(one, two)).toEqual([{ kind: "added", section: "measures", text: "count()" }]);
  });
});

describe("BuilderAskBar", () => {
  it("turns a sentence into builder state shown as row changes, applied on Apply", async () => {
    const api = mockApi({
      ops: {
        "sql.assist": () => ({
          task: "write",
          target: "builder",
          status: "ok",
          query: "SELECT …",
          dialect: "ketql",
          state: proposed,
          summary: "Purchases in the last month by country.",
          explanation: [],
          confidence: 0.9,
          validated: true,
          errors: [],
          cost_micros: 300,
        }),
      },
    });
    const onApply = vi.fn();
    const user = userEvent.setup();
    render(
      <ApiProvider api={api}>
        <BuilderAskBar envId="env_1" state={current} onApply={onApply} />
      </ApiProvider>,
    );
    await user.type(
      screen.getByRole("textbox", { name: "Ask" }),
      "purchases per country last month",
    );
    await user.click(screen.getByRole("button", { name: "Ask" }));

    const changes = await screen.findByRole("list", { name: "Proposed changes" });
    expect(within(changes).getByText("user.properties.country")).toBeTruthy();
    expect(within(changes).getByText("100 → 50")).toBeTruthy();
    expect(api.calls[0].input).toEqual({
      env_id: "env_1",
      task: "write",
      target: "builder",
      prompt: "purchases per country last month",
      state: current,
    });

    await user.click(screen.getByRole("button", { name: "Apply" }));
    expect(onApply).toHaveBeenCalledWith(proposed);
    expect(screen.queryByRole("list", { name: "Proposed changes" })).toBeNull();
  });

  it("shows a failed answer's errors and no Apply", async () => {
    const api = mockApi({
      ops: {
        "sql.assist": () => ({
          task: "write",
          status: "failed",
          query: null,
          state: null,
          explanation: [],
          confidence: 0.8,
          validated: false,
          errors: [{ message: "unknown relation events.bogus" }],
          escalation: "invalid",
          handoff: { message: "Write the query for: x" },
          cost_micros: 0,
        }),
      },
    });
    const user = userEvent.setup();
    render(
      <ApiProvider api={api}>
        <BuilderAskBar envId="env_1" state={current} onApply={() => {}} />
      </ApiProvider>,
    );
    await user.type(screen.getByRole("textbox", { name: "Ask" }), "x{Enter}");
    expect(await screen.findByText("unknown relation events.bogus")).toBeTruthy();
    expect(screen.queryByRole("button", { name: "Apply" })).toBeNull();
  });
});
