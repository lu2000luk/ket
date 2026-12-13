// The part of node's `Buffer` the script shim and the bridge emulator use (base64, hex and UTF-8 conversions), for
// the browser runner, where `globalThis.Buffer` is missing.
const enc = new TextEncoder();
const dec = new TextDecoder();

class Bytes extends Uint8Array {
  override toString(encoding = "utf8"): string {
    if (encoding === "base64") {
      let bin = "";
      for (let i = 0; i < this.length; i += 0x8000)
        bin += String.fromCharCode(...this.subarray(i, i + 0x8000));
      return btoa(bin);
    }
    if (encoding === "hex") return [...this].map((x) => x.toString(16).padStart(2, "0")).join("");
    return dec.decode(this);
  }
}

function from(v: string | ArrayLike<number> | ArrayBuffer, encoding = "utf8"): Bytes {
  if (typeof v !== "string") return new Bytes(v instanceof ArrayBuffer ? v : Array.from(v));
  if (encoding === "base64") {
    const bin = atob(
      v
        .replace(/[^A-Za-z0-9+/=_-]/g, "")
        .replace(/-/g, "+")
        .replace(/_/g, "/"),
    );
    const out = new Bytes(bin.length);
    for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
    return out;
  }
  if (encoding === "hex") {
    const out = new Bytes(v.length >> 1);
    for (let i = 0; i < out.length; i++) out[i] = Number.parseInt(v.slice(i * 2, i * 2 + 2), 16);
    return out;
  }
  return new Bytes(enc.encode(v));
}

// `from` shadows Uint8Array.from with node's (value, encoding) signature
export const ShimBuffer = Object.assign(Bytes, {
  from,
  isBuffer: (v: unknown) => v instanceof Bytes,
});

/** Installs the shim where node's Buffer is missing (the runner worker). */
export function installBuffer(): void {
  const g = globalThis as { Buffer?: unknown };
  g.Buffer ??= ShimBuffer;
}
