#!/bin/sh
# Lays out a KRM release for the Ket image (26 §11.4): every file of the GitHub release krm-v<version> is checked
# against the release's SHA256SUMS, then <out>/<os>-<arch>[-gpu]/krm (krm.exe on Windows) per binary, <out>/SHA256SUMS,
# and <out>/krm, the Linux binary of the image's own architecture (KET_KRM_BIN, the self-monitor).
# usage: krm-dist.sh <release download base URL> <version> <docker TARGETARCH> <out>
# An empty version lays out nothing (an image without KRM binaries, e.g. CI scans before the first KRM release).
set -eu
base=$1 version=$2 arch=$3 out=$4
mkdir -p "$out"
if [ -z "$version" ]; then
  echo "krm-dist: no KRM version given; the image has no KRM binaries"
  exit 0
fi
tmp=$(mktemp -d)
get() { curl -sSfL --retry 5 --retry-all-errors --retry-delay 5 -o "$tmp/$1" "$base/krm-v$version/$1"; }
get SHA256SUMS
# "<sum>  <file>" or, from a binary-mode sha256sum, "<sum> *<file>"
while read -r _sum file; do get "${file#\*}"; done < "$tmp/SHA256SUMS"
(cd "$tmp" && sha256sum -c SHA256SUMS)
n=0
for f in "$tmp"/krm-"$version"-*; do
  name=${f##*/}
  platform=${name#krm-"$version"-}
  bin=krm
  case $platform in *.exe) platform=${platform%.exe} bin=krm.exe ;; esac
  mkdir -p "$out/$platform"
  install -m 0755 "$f" "$out/$platform/$bin"
  n=$((n + 1))
done
# seven targets plus the two Linux GPU variants
if [ "$n" -ne 9 ]; then
  echo "krm-dist: expected 9 binaries in krm-v$version, found $n" >&2
  exit 1
fi
cp "$tmp/SHA256SUMS" "$out/SHA256SUMS"
case $arch in
  amd64 | "") self=linux-x86_64 ;;
  arm64) self=linux-aarch64 ;;
  *) echo "krm-dist: unsupported TARGETARCH $arch" >&2; exit 1 ;;
esac
ln -sf "$self/krm" "$out/krm"
rm -rf "$tmp"
echo "krm-dist: krm $version for $n platforms in $out"
