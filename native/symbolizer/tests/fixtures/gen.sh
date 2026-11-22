#!/bin/sh
# Regenerates the binary fixtures from src/ (run from this directory in a Debian trixie container):
#   docker run --rm -v "$PWD:/f" -w /f debian:trixie-20261104-slim sh gen.sh
# coupon.min.js(.map) needs esbuild 0.28.2 on PATH (the dev image has it); crash.sym and mapping.txt are hand-written.
set -e
apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends clang lld llvm gcc libc6-dev >/dev/null
# ELF with DWARF and a GNU build id
gcc -g -O0 -fno-stack-protector -fno-omit-frame-pointer -Wl,--build-id=sha1 -o crash.elf src/crash.c
# Mach-O arm64 linked by lld (no SDK needed: no external symbols), then its dSYM companion
clang -target arm64-apple-macos11 -g -O0 -fno-stack-protector -c src/crash.c -o /tmp/crash.o
$(ls /usr/lib/llvm-*/bin/ld64.lld | tail -1) -arch arm64 -platform_version macos 11.0 11.0 -e _main -o /tmp/crash /tmp/crash.o
$(ls /usr/lib/llvm-*/bin/dsymutil | tail -1) /tmp/crash -o /tmp/crash.dSYM
cp /tmp/crash.dSYM/Contents/Resources/DWARF/crash crash.dsym
if command -v esbuild >/dev/null; then
  esbuild src/coupon.ts --minify --sourcemap --sources-content=true --outfile=coupon.min.js
fi
