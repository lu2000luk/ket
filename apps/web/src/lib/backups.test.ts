// The backup plan editor's previews (13 §11): cron parsing, the next runs on a plan's wall clock, the GFS retention
// count after a year, and the chunked upload loop.
import { describe, expect, it } from "vitest";
import { describeSchedule, nextRuns, parseCron, retentionPreview, uploadChunks } from "./backups";

const iso = (ds: Date[]) => ds.map((d) => d.toISOString());

describe("parseCron", () => {
  it("reads lists, ranges, steps and names; 7 is Sunday", () => {
    const c = parseCron("*/15 8-10 1,15 JAN-MAR MON-FRI");
    expect(c?.minute).toEqual([0, 15, 30, 45]);
    expect(c?.hour).toEqual([8, 9, 10]);
    expect(c?.dom).toEqual([1, 15]);
    expect(c?.month).toEqual([1, 2, 3]);
    expect(c?.dow).toEqual([1, 2, 3, 4, 5]);
    expect(parseCron("0 0 * * 7")?.dow).toEqual([0]);
  });

  it("refuses what is not a 5-field expression", () => {
    for (const bad of [
      "",
      "* * * *",
      "60 * * * *",
      "* 24 * * *",
      "0 0 0 * *",
      "0 0 * 13 *",
      "5-1 * * * *",
      "a b c d e",
      "*/0 * * * *",
    ])
      expect(parseCron(bad)).toBeNull();
  });
});

describe("describeSchedule", () => {
  it("names hourly shapes and falls back to describeCron", () => {
    expect(describeSchedule("0 * * * *")).toBe("Every hour at :00");
    expect(describeSchedule("5 */6 * * *")).toBe("Every 6 hours at :05");
    expect(describeSchedule("15 3 * * *")).toBe("Every day at 03:15");
  });
});

describe("nextRuns (the cron preview)", () => {
  it("daily at 02:00 Berlin is 01:00 UTC in winter", () => {
    const runs = nextRuns("0 2 * * *", "Europe/Berlin", new Date("2026-12-04T10:00:00Z"));
    expect(iso(runs)).toEqual([
      "2026-12-05T01:00:00.000Z",
      "2026-12-06T01:00:00.000Z",
      "2026-12-07T01:00:00.000Z",
    ]);
  });

  it("and 00:00 UTC in summer", () => {
    const runs = nextRuns("0 2 * * *", "Europe/Berlin", new Date("2026-06-30T12:00:00Z"));
    expect(iso(runs)[0]).toBe("2026-07-01T00:00:00.000Z");
  });

  it("steps through the next quarter hours, strictly after now", () => {
    const runs = nextRuns("*/15 * * * *", "UTC", new Date("2026-12-04T10:15:00Z"));
    expect(iso(runs)).toEqual([
      "2026-12-04T10:30:00.000Z",
      "2026-12-04T10:45:00.000Z",
      "2026-12-04T11:00:00.000Z",
    ]);
  });

  it("skips the weekend for weekdays only", () => {
    const runs = nextRuns("30 8 * * 1-5", "UTC", new Date("2026-12-04T09:00:00Z"));
    expect(iso(runs)).toEqual([
      "2026-12-07T08:30:00.000Z",
      "2026-12-08T08:30:00.000Z",
      "2026-12-09T08:30:00.000Z",
    ]);
  });

  it("matches either day field when both are set", () => {
    // the 1st of the month or a Monday
    const runs = nextRuns("0 0 1 * 1", "UTC", new Date("2026-11-28T12:00:00Z"), 4);
    expect(iso(runs)).toEqual([
      "2026-11-30T00:00:00.000Z",
      "2026-12-01T00:00:00.000Z",
      "2026-12-07T00:00:00.000Z",
      "2026-12-14T00:00:00.000Z",
    ]);
  });

  it("finds a leap day and gives up on a date that never comes", () => {
    expect(iso(nextRuns("0 0 29 2 *", "UTC", new Date("2026-12-04T00:00:00Z"), 1))).toEqual([
      "2028-02-29T00:00:00.000Z",
    ]);
    expect(nextRuns("0 0 31 2 *", "UTC", new Date("2026-12-04T00:00:00Z"))).toEqual([]);
    expect(nextRuns("nope", "UTC", new Date())).toEqual([]);
  });
});

describe("retentionPreview (GFS after a year)", () => {
  const now = new Date("2026-12-04T12:00:00Z"); // a Friday
  const defaults = { keep_last: 3, daily: 7, weekly: 4, monthly: 6, yearly: 0 };

  it("daily plan with the defaults keeps 13", () => {
    // 7 newest days, 2 older weeks (Nov 22, Nov 15) and 4 older month ends (Oct, Sep, Aug, Jul)
    expect(retentionPreview(defaults, "0 2 * * *", now)).toBe(13);
  });

  it("an hourly plan keeps its newest 30 runs plus one per older bucket", () => {
    expect(retentionPreview({ ...defaults, keep_last: 30 }, "0 * * * *", now)).toBe(41);
  });

  it("counts buckets only over days that have a backup (weekly plan)", () => {
    expect(retentionPreview({ ...defaults, yearly: 1 }, "0 3 * * 0", now)).toBe(11);
  });

  it("keep_last alone, zeros, manual-only and invalid schedules", () => {
    expect(retentionPreview({ keep_last: 5 }, "0 2 * * *", now)).toBe(5);
    expect(retentionPreview({}, "0 2 * * *", now)).toBe(0);
    expect(retentionPreview(defaults, null, now)).toBeNull();
    expect(retentionPreview(defaults, "  ", now)).toBeNull();
    expect(retentionPreview(defaults, "bad", now)).toBeNull();
  });
});

describe("uploadChunks", () => {
  it("sends Content-Range chunks, resumes from the server's Range and returns the backup id", async () => {
    const seen: string[] = [];
    let held = 0;
    const fake = (async (_url: string, init: RequestInit) => {
      const range = (init.headers as Record<string, string>)["content-range"];
      seen.push(range);
      const [, first, last, total] = /bytes (\d+)-(\d+)\/(\d+)/.exec(range) ?? [];
      // the second chunk lands only halfway: the server holds less than was sent
      held = seen.length === 2 ? Number(first) + 2 : Number(last) + 1;
      if (held >= Number(total))
        return new Response(JSON.stringify({ backup_id: "bkp_1" }), { status: 201 });
      return new Response(null, { status: 308, headers: { range: `bytes=0-${held - 1}` } });
    }) as unknown as typeof fetch;
    const progress: number[] = [];
    const r = await uploadChunks(
      "/up",
      new Blob(["0123456789"]),
      4,
      (n) => progress.push(n),
      undefined,
      fake,
    );
    expect(r.backup_id).toBe("bkp_1");
    expect(seen).toEqual(["bytes 0-3/10", "bytes 4-7/10", "bytes 6-9/10"]);
    expect(progress).toEqual([4, 6, 10]);
  });

  it("reports the server's problem detail", async () => {
    const fake = (async () =>
      new Response(JSON.stringify({ detail: "not a ketbak file" }), {
        status: 422,
      })) as unknown as typeof fetch;
    await expect(
      uploadChunks("/up", new Blob(["x"]), 4, () => {}, undefined, fake),
    ).rejects.toThrow("not a ketbak file");
  });
});
