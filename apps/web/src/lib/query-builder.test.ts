import { describe, expect, it } from "vitest";
import {
  appendAt,
  type BuilderState,
  defaultState,
  fieldsOf,
  measureNames,
  outputNames,
  previewQuery,
  readyState,
  refLabel,
  stubVariables,
  updateAt,
} from "./query-builder";

const schema = {
  views: [
    {
      name: "events",
      columns: [
        { name: "event", type: "String" },
        { name: "timestamp", type: "DateTime64(3)" },
        { name: "user_id", type: "String" },
        { name: "properties", type: "JSON" },
      ],
    },
    { name: "sessions", columns: [{ name: "duration", type: "Float64" }] },
  ],
  properties: [
    { scope: "event" as const, key: "amount", type: "Float64" },
    { scope: "user" as const, key: "plan", type: "String" },
  ],
};
const labels = { properties: "Event properties", userProperties: "User properties", user: "User" };

describe("query builder state", () => {
  it("caps a preview at 100 rows and keeps a smaller limit", () => {
    expect(previewQuery("SELECT 1\nFROM events\nLIMIT 5000")).toBe(
      "SELECT 1\nFROM events\nLIMIT 100",
    );
    expect(previewQuery("SELECT 1\nFROM events\nLIMIT 20")).toBe("SELECT 1\nFROM events\nLIMIT 20");
    expect(previewQuery("SELECT 1\nFROM events\n")).toBe("SELECT 1\nFROM events\nLIMIT 100");
  });

  it("leaves half-made rows and dangling names out of the built state", () => {
    const s: BuilderState = {
      source: "events",
      filters: {
        all: [
          { ref: "events.event", op: "eq", value: "purchase" },
          { op: "eq" },
          { ref: "events.event", op: "eq", value: "" },
          { any: [{ ref: "events.event", op: "in", value: [] }] },
          { ref: "events.timestamp", op: "in_last", value: { n: 7, unit: "day" } },
        ],
      },
      summarize: {
        measures: [
          { fn: "count" },
          { fn: "sum" },
          { fn: "count_if", where: { all: [{ op: "eq" }] } },
        ],
        group_by: [{ ref: "" }],
        having: [
          { ref: "count", op: "gt", value: 3 },
          { ref: "gone", op: "gt", value: 3 },
        ],
      },
      sort: [
        { ref: "count", dir: "desc" },
        { ref: "sum_amount", dir: "asc" },
      ],
      limit: 99_999,
    };
    expect(readyState(s)).toEqual({
      source: "events",
      filters: {
        all: [
          { ref: "events.event", op: "eq", value: "purchase" },
          { ref: "events.timestamp", op: "in_last", value: { n: 7, unit: "day" } },
        ],
      },
      summarize: { measures: [{ fn: "count" }], having: [{ ref: "count", op: "gt", value: 3 }] },
      sort: [{ ref: "count", dir: "desc" }],
      limit: 10_000,
    });
  });

  it("names outputs as the server does", () => {
    expect(
      measureNames([
        { fn: "count" },
        { fn: "count" },
        { fn: "sum", ref: "events.properties.$amount" },
      ]),
    ).toEqual(["count", "count_2", "sum_amount"]);
    expect(
      outputNames({
        bucket: { ref: "events.timestamp", unit: "day" },
        group_by: [{ ref: "user.properties.country" }],
        measures: [{ fn: "uniq", ref: "events.user_id", as: "Buyers" }],
      }),
    ).toEqual([
      { name: "day", measure: false },
      { name: "country", measure: false },
      { name: "Buyers", measure: true },
    ]);
  });

  it("starts with the last 7 days counted per day", () => {
    expect(defaultState("events", schema)).toEqual({
      source: "events",
      filters: { all: [{ ref: "events.timestamp", op: "in_last", value: { n: 7, unit: "day" } }] },
      summarize: { measures: [{ fn: "count" }], bucket: { ref: "events.timestamp", unit: "day" } },
      sort: [{ ref: "day", dir: "asc" }],
      limit: 100,
    });
    expect(defaultState("sessions", schema)).toEqual({ source: "sessions", limit: 100 });
  });

  it("offers the source's columns, its properties and joined relations' fields", () => {
    const rels = [
      {
        id: "events.user",
        name: "user",
        label: "their user",
        kind: "sugar" as const,
        to: "users",
        key: null,
      },
    ];
    const before = fieldsOf({ source: "events" }, schema, rels, labels).map((f) => [f.ref, f.kind]);
    expect(before).toEqual([
      ["events.event", "text"],
      ["events.timestamp", "datetime"],
      ["events.user_id", "id"],
      ["events.properties.amount", "number"],
      ["user", "user"],
    ]);
    const joined = fieldsOf(
      { source: "events", joins: [{ relation: "events.user" }] },
      schema,
      rels,
      labels,
    );
    expect(joined.map((f) => f.ref)).toContain("user.properties.plan");
    expect(refLabel("user.properties.plan", "events")).toBe("user.plan");
    expect(refLabel("events.properties.amount", "events")).toBe("amount");
  });

  it("edits nested filter groups by path", () => {
    const g = {
      all: [{ ref: "a", op: "eq", value: 1 }, { any: [{ ref: "b", op: "eq", value: 2 }] }],
    };
    expect(appendAt(g, [1], { ref: "c", op: "eq", value: 3 })).toEqual({
      all: [
        { ref: "a", op: "eq", value: 1 },
        {
          any: [
            { ref: "b", op: "eq", value: 2 },
            { ref: "c", op: "eq", value: 3 },
          ],
        },
      ],
    });
    expect(updateAt(g, [1, 0], () => null)).toEqual({
      all: [{ ref: "a", op: "eq", value: 1 }, { any: [] }],
    });
  });

  it("gives dashboard variables a last-7-days stand-in", () => {
    const now = new Date("2026-12-03T10:00:00Z");
    expect(stubVariables("WHERE t BETWEEN {date_from} AND {date_to}", now)).toEqual({
      date_from: "2026-11-26",
      date_to: "2026-12-03",
    });
    expect(stubVariables("SELECT 1", now)).toEqual({});
  });
});
