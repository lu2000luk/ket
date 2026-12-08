import { describe, expect, it } from "vitest";
import { formatBits, qrEncode, reedSolomon, versionBits } from "./qr";

describe("qr", () => {
  it("computes the standard's error correction for HELLO WORLD 1-M", () => {
    const data = [32, 91, 11, 120, 209, 114, 220, 77, 67, 64, 236, 17, 236, 17, 236, 17];
    expect(reedSolomon(data, 10)).toEqual([196, 35, 39, 119, 235, 215, 231, 226, 93, 23]);
  });

  it("has the standard's format and version strings", () => {
    expect(formatBits(0)).toBe(0b101010000010010);
    expect(versionBits(7)).toBe(0b000111110010010100);
  });

  it("picks the smallest version and draws the fixed patterns", () => {
    const uri =
      "otpauth://totp/Ket:dev%40example.com?algorithm=SHA1&digits=6&issuer=Ket&period=30&secret=JBSWY3DPEHPK3PXPJBSWY3DPEHPK3PXP";
    const qr = qrEncode(uri);
    expect(qr).not.toBeNull();
    if (!qr) return;
    expect(qr.version).toBe(7);
    expect(qr.size).toBe(45);
    // finder corners, timing, the dark module
    for (const [x, y] of [
      [0, 0],
      [qr.size - 1, 0],
      [0, qr.size - 1],
    ])
      expect(qr.modules[y][x]).toBe(true);
    expect(qr.modules[6][8]).toBe(true);
    expect(qr.modules[6][9]).toBe(false);
    expect(qr.modules[qr.size - 8][8]).toBe(true);
    expect(qrEncode("x".repeat(300))).toBeNull();
  });
});
