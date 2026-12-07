// The pure marketing helpers: provider forms from JSON Schema, secret splitting, UTM targets, durations, keys.
import { describe, expect, it } from "vitest";
import {
  formatMs,
  KEY_RE,
  keyOf,
  offerValue,
  type ProviderSchema,
  parseDuration,
  partsOf,
  providerFields,
  secretRefFields,
  splitSecrets,
  utmTarget,
} from "@/lib/marketing";

const schema: ProviderSchema = {
  type: "object",
  required: ["from", "api_key_secret"],
  properties: {
    reply_to: { type: "string" },
    from: { type: "string", description: "sender address" },
    api_key: { type: "string", writeOnly: true },
    api_key_secret: { type: "string", format: "ket-secret" },
    region: { type: "string", enum: ["eu-west-1", "us-east-1"] },
    sandbox: { type: "boolean" },
    rate_per_s: { type: "integer", minimum: 1 },
  },
};

describe("provider forms", () => {
  it("builds fields from the schema: required first, kinds by type, ket-secret left to a picker", () => {
    const fields = providerFields(schema, (n) => n);
    expect(fields.map((f) => f.name)).toEqual([
      "from",
      "reply_to",
      "api_key",
      "region",
      "sandbox",
      "rate_per_s",
    ]);
    const by = Object.fromEntries(fields.map((f) => [f.name, f]));
    expect(by.from).toMatchObject({ kind: "text", required: true, help: "Sender address" });
    expect(by.api_key.kind).toBe("secret");
    expect(by.region).toMatchObject({
      kind: "select",
      options: [{ value: "eu-west-1" }, { value: "us-east-1" }],
    });
    expect(by.sandbox.kind).toBe("bool");
    expect(by.rate_per_s).toMatchObject({ kind: "number", min: 1, optional: true });
    expect(secretRefFields(schema)).toEqual([
      { name: "api_key_secret", required: true, prop: { type: "string", format: "ket-secret" } },
    ]);
  });

  it("sends write-only fields as secrets", () => {
    expect(splitSecrets(schema, { from: "a@b.c", api_key: "k" })).toEqual({
      config: { from: "a@b.c" },
      secrets: { api_key: "k" },
    });
  });
});

describe("utmTarget", () => {
  it("adds the non-empty UTM parameters and keeps the existing query", () => {
    expect(
      utmTarget("https://acme.dev/p?plan=pro", { source: "news", medium: "", campaign: "spring" }),
    ).toBe("https://acme.dev/p?plan=pro&utm_source=news&utm_campaign=spring");
  });
});

describe("durations", () => {
  it("round-trips", () => {
    expect(parseDuration("7d")).toBe(604_800_000);
    expect(parseDuration("1h 30m")).toBe(5_400_000);
    expect(parseDuration("soon")).toBeNull();
    expect(parseDuration("")).toBeNull();
    expect(formatMs(604_800_000)).toBe("7d");
    expect(formatMs(5_400_000)).toBe("1h 30m");
    expect(formatMs(null)).toBeNull();
  });
});

describe("keys and values", () => {
  it("derives a valid key from a name", () => {
    expect(keyOf("Welcome email – Ünïcode!")).toBe("welcome-email-unicode");
    expect(KEY_RE.test(keyOf("Welcome email"))).toBe(true);
  });

  it("formats offer values", () => {
    expect(offerValue("percent_off", 20)).toBe("20%");
    expect(offerValue("amount_off_micros", 5_000_000)).toBe("$5.00");
    expect(offerValue("trial_days", 14)).toBe("14d");
  });

  it("edits MJML or HTML, never both", () => {
    expect(partsOf(undefined, "email", true)).toEqual(["subject", "preheader", "mjml", "text"]);
    expect(partsOf(undefined, "email", false)).toEqual(["subject", "preheader", "html", "text"]);
    expect(partsOf(undefined, "webhook", true)).toEqual(["json"]);
  });
});
