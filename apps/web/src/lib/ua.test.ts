import { describe, expect, it } from "vitest";
import { countryLabel, parseUa, uaLine, uaTokens } from "./ua";

const IPHONE =
  "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1";

describe("ua", () => {
  it("parses the common browsers, OSes and devices", () => {
    expect(uaLine(parseUa(IPHONE))).toBe("Safari 18 · iOS 18.0 · iPhone (mobile)");
    expect(
      parseUa(
        "Mozilla/5.0 (Linux; Android 15; Pixel 9) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Mobile Safari/537.36",
      ),
    ).toEqual({
      browser: "Chrome",
      browserVersion: "140",
      os: "Android",
      osVersion: "15",
      device: "Pixel 9",
      type: "mobile",
    });
    expect(
      uaLine(
        parseUa(
          "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36 Edg/140.0.0.0",
        ),
      ),
    ).toBe("Edge 140 · Windows · desktop");
    expect(parseUa("curl/8.0")).toEqual({});
  });

  it("tokenizes losslessly", () => {
    const toks = uaTokens(IPHONE);
    expect(toks.map((x) => x.text).join("")).toBe(IPHONE);
    expect(toks.slice(0, 3)).toEqual([
      { kind: "product", text: "Mozilla" },
      { kind: "version", text: "/5.0" },
      { kind: "text", text: " " },
    ]);
    expect(toks.find((x) => x.kind === "platform")?.text).toBe(
      "(iPhone; CPU iPhone OS 18_0 like Mac OS X)",
    );
  });

  it("turns a country code into a flag and a name", () => {
    expect(countryLabel("br")).toEqual({ flag: "🇧🇷", name: "Brazil" });
    expect(countryLabel("Narnia")).toEqual({ flag: "", name: "Narnia" });
  });
});
