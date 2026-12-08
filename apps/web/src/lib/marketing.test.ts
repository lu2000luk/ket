// The pure marketing helpers: provider forms from JSON Schema, secret splitting, UTM targets, durations, keys.
import { describe, expect, it } from "vitest";
import {
  bodiesOf,
  bodyFormat,
  formatMs,
  KEY_RE,
  keyOf,
  offerValue,
  type ProviderSchema,
  parseDuration,
  partsOf,
  providerFields,
  REACT_EMAIL_STARTER,
  renderMode,
  secretRefFields,
  splitSecrets,
  switchBody,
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

  it("switches an email body between MJML, HTML and React", () => {
    expect(partsOf(undefined, "email", true, "tsx")).toEqual([
      "subject",
      "preheader",
      "tsx",
      "text",
    ]);
    // an older server without tsx in its capabilities still gets the React body before the text
    const caps = {
      channels: [],
      filters: [],
      mjml: true,
      namespace: {},
      parts: { email: ["subject", "preheader", "mjml", "html", "text"] },
    };
    expect(partsOf(caps, "email", true, "tsx")).toEqual(["subject", "preheader", "tsx", "text"]);
    expect(bodyFormat({ subject: "s", tsx: "x" }, true)).toBe("tsx");
    expect(bodyFormat({ html: "<p/>" }, true)).toBe("html");
    expect(bodyFormat({}, false)).toBe("html");
    const react = switchBody({ subject: "Hi", mjml: "<mjml/>", text: "t" }, "tsx");
    expect(react).toEqual({ subject: "Hi", text: "t", tsx: REACT_EMAIL_STARTER });
    expect(switchBody(react, "mjml")).toEqual({ subject: "Hi", text: "t", mjml: "" });
    // switching back restores the body kept aside (MJML → React → MJML loses nothing)
    const kept = bodiesOf({ subject: "Hi", mjml: "<mjml/>", text: "t" });
    expect(kept).toEqual({ mjml: "<mjml/>" });
    expect(switchBody(react, "mjml", kept)).toEqual({ subject: "Hi", text: "t", mjml: "<mjml/>" });
    expect(renderMode(REACT_EMAIL_STARTER)).toBe("static");
    const pm = "---\nsubject: x\nrender: per_message\n---\nexport default () => null;";
    expect(renderMode(pm)).toBe("per_message");
    expect(renderMode("export default () => null;")).toBe("static");
  });
});
