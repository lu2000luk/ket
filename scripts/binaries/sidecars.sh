#!/bin/sh
# Puts the sidecars of the single-file binary (11 §11) into server/rel/overlays, which the release copies into the
# payload: bin/workerd, bin/esbuild, bin/ket-symbolizer (built here from its Cargo.lock) and tsc/lib (the
# TypeScript 7 native tsc beside its lib.*.d.ts). Same pins as deploy/docker/Dockerfile; every tarball is checked
# against its sha256. Usage: scripts/binaries/sidecars.sh linux_x64|linux_arm64|macos_arm64 (from the repo root).
set -eu

target="${1:?usage: sidecars.sh linux_x64|linux_arm64|macos_arm64}"
workerd=1.20261120.1
esbuild=0.28.2
tsc=7.0.2

case "$target" in
  linux_x64)
    wd=linux-64 wd_sum=ea2c2fa9849666d460a572f02d21b3e057a0ebaba23af49386e9b4dee5ef7faf
    eb=linux-x64 eb_sum=9573bb2233aab0f9ea7647d5cca9726113cc1768de61d66b17267f4db84488f6
    ts=linux-x64 ts_sum=7ecad6f67377e831856367ab062ef394f21506a611405bf8ac0ff039348637d3 ;;
  linux_arm64)
    wd=linux-arm64 wd_sum=2680e5abc2498bb8e44506666d870c97aa6585c7f7e39bb5dbcf5b0b6857f35f
    eb=linux-arm64 eb_sum=a96dbfa41d3ef5dbd1ef22b1c10d5187be9267e86093a870f06402a7ec931596
    ts=linux-arm64 ts_sum=c83d931ac9dd7549cde6e71246aa9d6a9812843023df3e277fe3b5dcf41dd0ea ;;
  macos_arm64)
    wd=darwin-arm64 wd_sum=6b4f3fbb24305aa95fedf77036f60d1b83902906a7876aa90bfae049e91ec784
    eb=darwin-arm64 eb_sum=1980cde09749094452b20d36ff267585ccb3f72749c7bc97291cd9996ccf5a2a
    ts=darwin-arm64 ts_sum=902e2fe1cf0799198ef902c6b8c310a450fef629a6baba41d45641ef75c04ebd ;;
  *) echo "unknown target $target" >&2; exit 2 ;;
esac

out=server/rel/overlays
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$out/bin" "$out/tsc"

# fetch <npm path> <sha256> <file>
fetch() {
  curl -sSfL -o "$3" "https://registry.npmjs.org/$1"
  if command -v sha256sum >/dev/null; then sum="$(sha256sum "$3" | cut -c1-64)"; else sum="$(shasum -a 256 "$3" | cut -c1-64)"; fi
  [ "$sum" = "$2" ] || { echo "sha256 mismatch for $1: $sum" >&2; exit 1; }
}

fetch "@cloudflare/workerd-$wd/-/workerd-$wd-$workerd.tgz" "$wd_sum" "$tmp/wd.tgz"
tar xzf "$tmp/wd.tgz" -C "$tmp" package/bin/workerd && mv "$tmp/package/bin/workerd" "$out/bin/workerd"

fetch "@esbuild/$eb/-/$eb-$esbuild.tgz" "$eb_sum" "$tmp/eb.tgz"
tar xzf "$tmp/eb.tgz" -C "$tmp" package/bin/esbuild && mv "$tmp/package/bin/esbuild" "$out/bin/esbuild"

fetch "@typescript/typescript-$ts/-/typescript-$ts-$tsc.tgz" "$ts_sum" "$tmp/ts.tgz"
rm -rf "$out/tsc/lib" && tar xzf "$tmp/ts.tgz" -C "$tmp" package/lib && mv "$tmp/package/lib" "$out/tsc/lib"

(cd native/symbolizer && cargo build --release --locked)
cp native/symbolizer/target/release/ket-symbolizer "$out/bin/ket-symbolizer"
chmod 755 "$out/bin/workerd" "$out/bin/esbuild" "$out/bin/ket-symbolizer" "$out/tsc/lib/tsc"
echo "sidecars for $target in $out"
