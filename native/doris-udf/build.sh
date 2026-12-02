#!/usr/bin/env sh
# Builds the ket_funnel Doris UDAF jar (docs/plan/11-analytics-backends-and-install.md section 7.6) with nothing but
# a JDK (javac + jar, no Maven): Java 8 bytecode, so Doris BEs on JDK 8 (2.1) and 17 (3.x) both load it, and a
# reproducible jar (fixed entry dates, sorted entries, no manifest), so its md5 depends only on the sources and the
# JDK release (pinned in native/doris-udf/mise.toml).
#
#   build.sh                 -> server/priv/doris/udf/ket-udf.jar (KET_UDF_JAR overrides the path)
#   build.sh golden [file]   -> builds, then runs the golden runner on the Elixir oracle's fixture
#                               (default server/test/support/golden/doris/udf/funnel_oracle.json)
set -eu

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
out="$here/out"
jar_path="${KET_UDF_JAR:-$root/server/priv/doris/udf/ket-udf.jar}"

rm -rf "$out"
mkdir -p "$out" "$(dirname "$jar_path")"
javac --release 8 -Xlint:-options -encoding UTF-8 -d "$out" "$here"/src/ket/udf/*.java
rm -f "$jar_path"
jar --create --file "$jar_path" --date=2026-01-01T00:00:00Z --no-manifest \
  -C "$out" ket/udf/KetFunnel.class -C "$out" 'ket/udf/KetFunnel$State.class'
echo "ket-udf.jar: $jar_path"

if [ "${1:-}" = golden ]; then
  java -cp "$out" ket.udf.KetFunnelGolden "${2:-$root/server/test/support/golden/doris/udf/funnel_oracle.json}"
fi
